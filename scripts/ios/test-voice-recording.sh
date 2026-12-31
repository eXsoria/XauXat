#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
out=${VOICE_TEST_OUTPUT:-"$temp/proof"}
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
swiftc "$root/apps/ios/Shared/Views/Chat/ComposeMessage/VoiceRecordingInteraction.swift" \
  "$root/scripts/ios/voice-recording-tests/InteractionTests.swift" -o "$temp/interaction-tests"
"$temp/interaction-tests" | tee "$out/interaction.log"
python3 "$root/scripts/ios/extract-voice-touch-tests.py" "$root" "$temp/TouchHandlers.swift"
swiftc "$root/apps/ios/Shared/Views/Chat/ComposeMessage/VoiceRecordingInteraction.swift" \
  "$temp/TouchHandlers.swift" "$root/scripts/ios/voice-recording-tests/TouchCancellationTests.swift" \
  -o "$temp/touch-cancellation-tests"
"$temp/touch-cancellation-tests" | tee "$out/touch-cancellation.log"
swiftc "$root/apps/ios/Shared/Views/Chat/ComposeMessage/VoiceRecordingInteraction.swift" \
  "$temp/TouchHandlers.swift" "$root/scripts/ios/voice-recording-tests/PermissionTests.swift" \
  -o "$temp/permission-tests"
"$temp/permission-tests" | tee "$out/permission.log"
python3 "$root/scripts/ios/voice-recording-tests/make-project.py" "$root" "$temp/project"
xcodebuild -list -json -project "$temp/project/VoiceHarness.xcodeproj" > "$out/project.json"
# Compile before booting iOS: the Intel runner has limited memory, and a fresh
# simulator's migration should not compete with SwiftUI compilation.
xcodebuild -project "$temp/project/VoiceHarness.xcodeproj" -scheme VoiceHarness \
  -destination 'generic/platform=iOS Simulator' -parallel-testing-enabled NO \
  -derivedDataPath "$temp/build" build-for-testing ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$out/build.log"
fixture=$(python3 "$root/scripts/ios/simulator-fixture.py" "iPhone 14 Pro" "${VOICE_TEST_RUNTIME:-}" "${VOICE_TEST_DEVICE_TYPE:-}")
read -r runtime type <<< "$fixture"
udid=$(xcrun simctl create XauXat-Voice "$type" "$runtime")
run_tests() {
  xcrun simctl boot "$udid" &&
    xcrun simctl bootstatus "$udid" -b &&
    xcrun simctl install "$udid" "$temp/build/Build/Products/Debug-iphonesimulator/VoiceHarness.app" &&
    xcrun simctl privacy "$udid" grant microphone pt.exsoria.voice-harness || return
  xcodebuild -project "$temp/project/VoiceHarness.xcodeproj" -scheme VoiceHarness \
    -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
    -derivedDataPath "$temp/build" -resultBundlePath "$out/VoiceRecording.xcresult" \
    test-without-building CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$out/tests.log"
  return "${PIPESTATUS[0]}"
}

result=0
run_tests || result=$?
if (( result != 0 )) &&
    grep -Eqs 'before establishing connection|Timed out waiting for AX loaded notification|Timed out while loading Accessibility' "$out/tests.log" &&
    ! grep -Fqs "Test Case '-[" "$out/tests.log"; then
  # The test runner died before running a test. Keep its diagnostics and retry once.
  mv "$out/tests.log" "$out/first-attempt-tests.log"
  if [[ -d "$out/VoiceRecording.xcresult" ]]; then
    mv "$out/VoiceRecording.xcresult" "$out/VoiceRecordingFirstAttempt.xcresult"
  fi
  xcrun simctl shutdown "$udid" || true
  result=0
  run_tests || result=$?
fi
permission_test=testPermissionGrantedAfterFingerReleasedDoesNotStartRecording
if (( result != 0 )) &&
    [[ $(grep -Ec "^Test Case .* failed \(" "$out/tests.log") == 1 ]] &&
    grep -Eq "^Test Case .* $permission_test\]' failed \(" "$out/tests.log" &&
    grep -Eq "error: .* $permission_test\] : .*Timed out while resetting authorization status" "$out/tests.log" &&
    ! grep -Fq 'Restarting after' "$out/tests.log"; then
  # The simulator did not reset the microphone permission in time, so this test
  # never opened the app. Every other test passed: run this one again, once.
  result=0
  xcodebuild -project "$temp/project/VoiceHarness.xcodeproj" -scheme VoiceHarness \
    -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
    -derivedDataPath "$temp/build" -resultBundlePath "$out/VoicePermissionRetry.xcresult" \
    -only-testing:"VoiceHarnessUITests/VoiceRecordingTests/$permission_test" \
    test-without-building CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$out/permission-retry-tests.log" || result=$?
fi
if [[ -d "$out/VoiceRecording.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$out/VoiceRecording.xcresult" --output-path "$out/screenshots" || true
fi
exit "$result"
