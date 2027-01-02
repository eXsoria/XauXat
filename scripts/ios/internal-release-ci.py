"""Exact-source device/safety release gate for the explicitly requested internal 377.
The ordinary TestFlight workflow still requires the whole CI to succeed.
"""
import json
import os
import re
import subprocess
import sys

REQUIRED = frozenset({
    "Select native core runner",
    "XauXat native core (arm64)",
    "Latest iOS Release device (arm64)",
    "Opening and authentication transitions",
    "Notification configuration and signing guards",
    "Kill switch promotion and interruption recovery",
    "Calls survive a network change without ending",
    "Message history recovery",
    "SMP relay and migration compatibility",
    "QR images and photo library",
})
REPO = "eXsoria/XauXat"


def validate_run(run, sha):
    if (not re.fullmatch(r"[a-f0-9]{40}", sha)
            or run["head_sha"] != sha
            or run["head_branch"] != "xauxat/main"
            or run["event"] != "push"
            or run["path"] != ".github/workflows/xauxat-ios.yml"):
        raise ValueError("Unexpected iOS workflow source")


def evaluate_jobs(jobs, run_status):
    found = {}
    for job in jobs:
        name = job["name"]
        if name in REQUIRED:
            if name in found:
                raise ValueError("Duplicate required job: " + name)
            found[name] = job
    failed = sorted(name for name, job in found.items()
                    if job["status"] == "completed" and job["conclusion"] != "success")
    outstanding = sorted(name for name in REQUIRED
                         if name not in found or found[name]["status"] != "completed"
                         or found[name]["conclusion"] != "success")
    if failed or (outstanding and run_status == "completed"):
        return "blocked", outstanding
    if outstanding:
        return "waiting", outstanding
    return "ready", []


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path], text=True))


def main():
    run_id, sha = sys.argv[1:]
    if os.environ["GITHUB_REPOSITORY"] != REPO or not re.fullmatch(r"[1-9][0-9]*", run_id):
        raise ValueError("Unexpected release repository or run ID")
    run = api("repos/" + REPO + "/actions/runs/" + run_id)
    validate_run(run, sha)
    if str(run["id"]) != run_id:
        raise ValueError("Unexpected run ID")
    response = api("repos/" + REPO + "/actions/runs/" + run_id + "/jobs?filter=latest&per_page=100")
    if response["total_count"] != len(response["jobs"]):
        raise ValueError("Incomplete job response")
    result, outstanding = evaluate_jobs(response["jobs"], run["status"])
    print("Device release gate: " + result + "; outstanding: " + ", ".join(outstanding), file=sys.stderr)
    print(result)


if __name__ == "__main__":
    main()
