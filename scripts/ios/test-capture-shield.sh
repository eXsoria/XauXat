#!/usr/bin/env bash
# Takes real captures of a test screen protected by the production capture shield.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
out=${CAPTURE_SHIELD_TEST_OUTPUT:-"$temp/proof"}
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
python3 "$root/scripts/ios/capture-shield-tests/make-project.py" "$root" "$temp/project"
read -r runtime type < <(xcrun simctl list runtimes available --json | python3 -c '
import json, sys
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r["name"].startswith("iOS")]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    phones = [d for d in runtime.get("supportedDeviceTypes", []) if d["name"].startswith("iPhone") and d["name"].endswith("Pro")]
    if phones:
        print(runtime["identifier"], phones[-1]["identifier"])
        sys.exit()
sys.exit("No installed iOS runtime supports an iPhone Pro")
')
boot_simulator() {
  udid=$(xcrun simctl create XauXat-Capture-Shield "$type" "$runtime")
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b > "$out/boot.log"
}
run_tests() {
  xcodebuild -project "$temp/project/ConnectionBannerHarness.xcodeproj" -scheme ConnectionBannerHarness \
    -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO -collect-test-diagnostics never \
    -derivedDataPath "$temp/build" -resultBundlePath "$out/CaptureShield.xcresult" \
    test CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES 2>&1 | tee "$out/tests.log"
}
boot_simulator
status=0
run_tests || status=$?
if (( status != 0 )) &&
    grep -Eq 'Timed out waiting for AX loaded notification|Timed out while loading Accessibility' "$out/tests.log" &&
    ! grep -Eiq "Test case '.+' (started|passed|failed|skipped)" "$out/tests.log"; then
  # The simulator failed to initialise XCTest. Never retry a test failure.
  mv "$out/boot.log" "$out/first-attempt-boot.log"
  mv "$out/tests.log" "$out/first-attempt-tests.log"
  if [[ -d "$out/CaptureShield.xcresult" ]]; then
    mv "$out/CaptureShield.xcresult" "$out/CaptureShieldFirstAttempt.xcresult"
  fi
  shutdown_simulator
  boot_simulator
  status=0
  run_tests || status=$?
fi
if [[ -d "$out/CaptureShield.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$out/CaptureShield.xcresult" --output-path "$out/screenshots" || true
fi
exit "$status"
