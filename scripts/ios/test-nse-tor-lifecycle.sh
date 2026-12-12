#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
# Supply a counting thread and scripted controller, keeping the production queue and deadline.
sed -e '/^import SimpleXChat$/d' -e '/^@preconcurrency import Tor$/d' \
    "$root/apps/ios/SimpleX NSE/NSEEmbeddedTorManager.swift" > "$temp/main.swift"
cat "$root/scripts/ios/nse-tor-lifecycle-tests.swift" >> "$temp/main.swift"
swiftc "$temp/main.swift" -o "$temp/lifecycle"
"$temp/lifecycle" "$temp" timeout
"$temp/lifecycle" "$temp" finished
"$temp/lifecycle" "$temp" new-process
