#!/usr/bin/env bash
# Compiles the notification extension's actual Tor manager on macOS against a
# model of the pinned framework's control dispatch. No Tor runtime, no network.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
tests="$root/scripts/ios/nse-tor-tests"
swiftc -swift-version 5 -emit-library -emit-module -module-name SimpleXChat \
  "$tests/NSESupportStub.swift" -emit-module-path "$temp/SimpleXChat.swiftmodule" -o "$temp/libSimpleXChat.dylib"
swiftc -swift-version 5 -emit-library -emit-module -module-name Tor \
  "$tests/NSETorStub.swift" -emit-module-path "$temp/Tor.swiftmodule" -o "$temp/libTor.dylib"
swiftc -swift-version 5 -emit-library -emit-module -module-name Network \
  "$root/scripts/ios/tor-recovery-tests/NetworkStub.swift" \
  -emit-module-path "$temp/Network.swiftmodule" -o "$temp/libNetwork.dylib"
swiftc -swift-version 5 -parse-as-library -I "$temp" -L "$temp" -lTor -lSimpleXChat -lNetwork \
  -Xlinker -rpath -Xlinker "$temp" \
  "$root/apps/ios/SimpleX NSE/NSEEmbeddedTorManager.swift" "$tests/NSETests.swift" \
  -o "$temp/nse-tor-tests"
for run in $(seq 1 "${NSE_TOR_REPEATS:-5}"); do
  echo "NSE Tor repeat $run/${NSE_TOR_REPEATS:-5}"
  "$temp/nse-tor-tests"
done
