#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
out=${CONNECTION_BANNER_TEST_OUTPUT:-"$temp/proof"}
mkdir -p "$out"
udid=""
shutdown_simulator() {
  if [[ -n "$udid" ]]; then
    xcrun simctl shutdown "$udid" || true
    xcrun simctl delete "$udid" || true
    udid=""
  fi
}
cleanup() {
  shutdown_simulator
  rm -rf "$temp"
}
trap cleanup EXIT
python3 "$root/scripts/ios/connection-banner-tests/make-project.py" "$root" "$temp/project"
# The status shown for each network, chat and Tor state is plain logic: check it on the host first.
xcrun swiftc -swift-version 5 -parse-as-library "$temp/project/Status.swift" \
  "$root/scripts/ios/connection-banner-tests/StatusChecks.swift" -o "$temp/check-status"
"$temp/check-status"
xcodebuild -list -json -project "$temp/project/ConnectionBannerHarness.xcodeproj" > "$out/project.json"

# A phone with a Dynamic Island and the smallest supported screen, which has neither that nor a notch.
runtime_for() {
  xcrun simctl list runtimes available --json | python3 -c '
import json, os, sys
wanted, pinned = sys.argv[1], os.environ.get("CONNECTION_BANNER_TEST_RUNTIME")
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r["name"].startswith("iOS")]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    if pinned and runtime["identifier"] != pinned:
        continue
    for device in runtime.get("supportedDeviceTypes", []):
        if device["name"] == wanted:
            print(runtime["identifier"], device["identifier"])
            sys.exit()
sys.exit("No installed iOS runtime supports the " + wanted + " test fixture")
' "$1"
}

boot_once() {
  udid=$(xcrun simctl create "XauXat-Connection-Banner" "$2" "$1") || return
  xcrun simctl boot "$udid" || return
  python3 - "$udid" "$3" <<'PY'
import subprocess
import sys
with open(sys.argv[2], "w") as log:
    try:
        subprocess.run(["xcrun", "simctl", "bootstatus", sys.argv[1], "-b"],
                       stdout=log, stderr=subprocess.STDOUT, timeout=600, check=True)
    except subprocess.TimeoutExpired:
        raise SystemExit("Simulator boot did not finish within ten minutes; see the boot log")
PY
}

boot_simulator() {
  boot_once "$@" && return
  # A busy runner can leave a simulator stuck while it boots. Try a new one once.
  if [[ -f "$3" ]]; then mv "$3" "${3%.log}-stuck.log"; fi
  shutdown_simulator
  boot_once "$@"
}

run_tests() {
  xcodebuild -project "$temp/project/ConnectionBannerHarness.xcodeproj" -scheme ConnectionBannerHarness \
    -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
    -derivedDataPath "$temp/build" -resultBundlePath "$1/ConnectionBanner.xcresult" \
    test CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES 2>&1 | tee "$1/tests.log"
  return "${PIPESTATUS[0]}"
}

result=0
for device in "iPhone 14 Pro" "iPhone SE (3rd generation)"; do
  read -r runtime type < <(runtime_for "$device")
  proof="$out/$(echo "$device" | tr -c 'A-Za-z0-9\n' '-')"
  mkdir -p "$proof"
  boot_simulator "$runtime" "$type" "$proof/boot.log"
  status=0
  run_tests "$proof" || status=$?
  if (( status != 0 )) &&
      grep -Eq 'Timed out waiting for AX loaded notification|Timed out while loading Accessibility' "$proof/tests.log" &&
      ! grep -Fq "Test Case '-[" "$proof/tests.log"; then
    # The XCTest daemon failed before running a test. Keep its diagnostics and retry once.
    mv "$proof/boot.log" "$proof/first-attempt-boot.log"
    mv "$proof/tests.log" "$proof/first-attempt-tests.log"
    if [[ -d "$proof/ConnectionBanner.xcresult" ]]; then
      mv "$proof/ConnectionBanner.xcresult" "$proof/ConnectionBannerFirstAttempt.xcresult"
    fi
    shutdown_simulator
    boot_simulator "$runtime" "$type" "$proof/boot.log"
    status=0
    run_tests "$proof" || status=$?
  fi
  if [[ -d "$proof/ConnectionBanner.xcresult" ]]; then
    xcrun xcresulttool export attachments --path "$proof/ConnectionBanner.xcresult" --output-path "$proof/screenshots" || true
  fi
  shutdown_simulator
  if (( status != 0 )); then result=$status; fi
done
exit "$result"
