#!/usr/bin/env bash
# Compiles the pure call wake sources of the iOS app and its shared framework on
# macOS and checks them against the vectors shared with the service. No network.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
sources=(
  "$root/apps/ios/SimpleXChat/XauXatCallWakeProtocol.swift"
  "$root/apps/ios/SimpleXChat/XauXatCallWakeState.swift"
  "$root/apps/ios/SimpleXChat/XauXatCallWakePeerKey.swift"
  "$root/apps/ios/SimpleXChat/XauXatCallWakeDisposition.swift"
  "$root/apps/ios/Shared/Model/XauXatCallWakeHTTP.swift"
  "$root/apps/ios/Shared/Model/XauXatCallWakeRingPolicy.swift"
)
# These import the shared framework, whose sources are part of the test binary.
for name in XauXatCallWakeIntent XauXatCallWakeManager; do
  sed '/^import XauXatCore$/d' "$root/apps/ios/Shared/Model/$name.swift" > "$temp/$name.swift"
  sources+=("$temp/$name.swift")
done
swiftc -swift-version 5 "${sources[@]}" "$root/scripts/ios/call-wake-tests/Storage.swift" \
  "$root/scripts/ios/call-wake-tests/ManagerTests.swift" \
  "$root/scripts/ios/call-wake-tests/main.swift" -o "$temp/call-wake-tests"
"$temp/call-wake-tests" "$root/server/call-wake/testdata/vectors.json"
