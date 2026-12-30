#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
out=${AVATAR_TEST_OUTPUT:-"$temp/proof"}
mkdir -p "$out"
udid=""
cleanup() {
  if [[ -n "$udid" ]]; then
    xcrun simctl shutdown "$udid" || true
    xcrun simctl delete "$udid" || true
  fi
  rm -rf "$temp"
}
trap cleanup EXIT
python3 "$root/scripts/ios/avatar-editor-tests/make-project.py" "$root" "$temp/project"
xcodebuild -list -json -project "$temp/project/AvatarHarness.xcodeproj" > "$out/project.json"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun swiftc -swift-version 5 -typecheck -sdk "$sdk" -target arm64-apple-ios15.0-simulator "$temp/project/Camera.swift"
# Keep SwiftUI compilation from sharing memory with a running simulator.
xcodebuild -project "$temp/project/AvatarHarness.xcodeproj" -scheme AvatarHarness \
  -destination 'generic/platform=iOS Simulator' -parallel-testing-enabled NO \
  -derivedDataPath "$temp/build" build-for-testing ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$out/build.log"
fixture=$(python3 "$root/scripts/ios/simulator-fixture.py" "iPhone 14 Pro")
read -r runtime type <<< "$fixture"
udid=$(xcrun simctl create XauXat-Avatar "$type" "$runtime")
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$temp/build/Build/Products/Debug-iphonesimulator/AvatarHarness.app"
set +e
xcodebuild -project "$temp/project/AvatarHarness.xcodeproj" -scheme AvatarHarness \
  -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
  -derivedDataPath "$temp/build" -resultBundlePath "$out/AvatarEditor.xcresult" \
  test-without-building CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$out/tests.log"
result=${PIPESTATUS[0]}
set -e
if [[ -d "$out/AvatarEditor.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$out/AvatarEditor.xcresult" --output-path "$out/screenshots" || true
fi
exit "$result"
