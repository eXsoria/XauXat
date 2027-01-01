#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
out=${HOME_CHAT_TEST_OUTPUT:-"$temp/proof"}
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
# Exercise the same preview and VoiceOver paths, including the filename fallback.
sed -n '/^extension ChatItem {$/,/^}$/p' "$root/apps/ios/Shared/Model/XauXatCodeLockedContent.swift" > "$temp/main.swift"
cat "$root/scripts/ios/home-chat-tests/FilePreview.swift" >> "$temp/main.swift"
xcrun swiftc -swift-version 5 "$temp/main.swift" -o "$temp/check-file-preview"
"$temp/check-file-preview"
python3 "$root/scripts/ios/home-chat-tests/make-project.py" "$root" "$temp/project"
xcrun swiftc -swift-version 5 -parse-as-library "$temp/project/GroupPicker.swift" -o "$temp/check-picker"
"$temp/check-picker"
xcodebuild -list -json -project "$temp/project/HomeChatHarness.xcodeproj" > "$out/project.json"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun swiftc -swift-version 5 -typecheck -parse-as-library -sdk "$sdk" \
  -target "$(uname -m)-apple-ios15.0-simulator" "$temp/project/Harness.swift" "$temp/project/Rows.swift"
read -r runtime type < <(xcrun simctl list runtimes available --json | python3 -c '
import json, sys
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r["name"].startswith("iOS")]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    for device in runtime.get("supportedDeviceTypes", []):
        if device["name"] == "iPhone 14 Pro":
            print(runtime["identifier"], device["identifier"])
            sys.exit()
sys.exit("No installed iOS runtime supports the iPhone 14 Pro test fixture")
')
boot_simulator() {
  udid=$(xcrun simctl create XauXat-Home-Chats "$type" "$runtime")
  xcrun simctl boot "$udid"
  python3 - "$udid" "$out/boot.log" <<'PY'
import subprocess
import sys
with open(sys.argv[2], "w") as log:
    try:
        subprocess.run(["xcrun", "simctl", "bootstatus", sys.argv[1], "-b"],
                       stdout=log, stderr=subprocess.STDOUT, timeout=600, check=True)
    except subprocess.TimeoutExpired:
        raise SystemExit("Simulator boot did not finish within ten minutes; see boot.log")
PY
}

run_tests() {
  xcodebuild -project "$temp/project/HomeChatHarness.xcodeproj" -scheme HomeChatHarness \
    -destination "platform=iOS Simulator,id=$udid" -destination-timeout 180 -parallel-testing-enabled NO \
    -derivedDataPath "$temp/build" -resultBundlePath "$out/HomeChats.xcresult" \
    test CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES 2>&1 | tee "$out/tests.log"
  return "${PIPESTATUS[0]}"
}

boot_simulator
result=0
run_tests || result=$?
if (( result != 0 )) &&
    grep -Eq 'Timed out waiting for AX loaded notification|Timed out while loading Accessibility|Unable to find a device matching the provided destination specifier' "$out/tests.log" &&
    ! grep -Fq "Test Case '-[" "$out/tests.log"; then
  # The XCTest daemon failed before running a test. Keep its diagnostics and retry once.
  mv "$out/boot.log" "$out/first-attempt-boot.log"
  mv "$out/tests.log" "$out/first-attempt-tests.log"
  if [[ -d "$out/HomeChats.xcresult" ]]; then
    mv "$out/HomeChats.xcresult" "$out/HomeChatsFirstAttempt.xcresult"
  fi
  shutdown_simulator
  boot_simulator
  result=0
  run_tests || result=$?
fi
if [[ -d "$out/HomeChats.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$out/HomeChats.xcresult" --output-path "$out/screenshots" || true
fi
exit "$result"
