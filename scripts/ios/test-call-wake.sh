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
  "$root/apps/ios/Shared/Model/XauXatCallWakeHTTP.swift"
)
swiftc -swift-version 5 "${sources[@]}" "$root/scripts/ios/call-wake-tests/Storage.swift" \
  "$root/scripts/ios/call-wake-tests/main.swift" -o "$temp/call-wake-tests"
"$temp/call-wake-tests" "$root/server/call-wake/testdata/vectors.json"
