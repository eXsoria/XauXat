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
    if (uploaded["attributes"].get("usesNonExemptEncryption") is None
            and os.environ.get("APPROVED_EXEMPTION") == "true"):
        # A separate, explicit decision for this newly uploaded internal build.
        # Never change an existing declaration or set an app-wide default.
        proof = json.loads(Path(os.environ["RUNNER_TEMP"], "testflight-preflight.json").read_text())
        if (proof["build_number"] != build or not proof["unused"] or proof["app_id"] != app
                or proof["source"] != os.environ["NEXT_SHA"] or uploaded["attributes"]["version"] != str(build)):
            raise RuntimeError("Unexpected preflight record")
        uploaded = api("v1/builds/" + bid, "PATCH", {"data": {
            "type": "builds", "id": bid, "attributes": {"usesNonExemptEncryption": False}}})["data"]
    if uploaded["attributes"].get("usesNonExemptEncryption") is not False:
        raise RuntimeError("Check export compliance for the existing build in App Store Connect")
    result = tf["publish_internal"](api, uploaded, Path("docs/xauxat/NEXT_TESTFLIGHT.txt").read_text().strip())
    print(result["internal_build_state"], result["internal_testers"], "internal tester")
else:
    raise ValueError("Unknown operation")
result["source"] = os.environ["NEXT_SHA"]
Path(os.environ["RUNNER_TEMP"], "testflight-" + mode + ".json").write_text(json.dumps(result))
