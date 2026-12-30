#!/usr/bin/env bash
# Manual check, not part of CI: it needs macOS and a network that reaches Tor.
#
# Reproduces "connection stuck after returning from the background" with the
# production EmbeddedTorManager, the pinned wrapper and the pinned engine, then
# shows the same runtime recovering. The reclaim is the kernel call iOS uses on
# a suspended app; it is no substitute for the physical-device check.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tests="$root/scripts/ios/tor-reclaim-tests"
adapters="$root/scripts/ios/tor-recovery-tests"
engine=${XAUXAT_TOR_ENGINE:-$root/apps/ios/Pods/Tor/tor-nolzma.xcframework}
slice="$engine/macos-arm64_x86_64"
# pod install renames the archive so that -ltor-nolzma finds it; upstream ships it without "lib".
archive="$slice/libtor-nolzma.a"
if [ ! -f "$archive" ]; then archive="$slice/tor-nolzma.a"; fi
if [ ! -f "$archive" ]; then
  echo "Run pod install in apps/ios, or set XAUXAT_TOR_ENGINE to the pinned tor-nolzma.xcframework." >&2
  exit 2
fi
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir "$temp/wrapper" "$temp/objects"
python3 - "$temp/wrapper" <<'PY'
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sys
import urllib.request

target = Path(sys.argv[1])
# Exact source commit used by the pinned 409.17.1 CocoaPod, not a mutable branch.
url = 'https://raw.githubusercontent.com/iCepa/Tor.framework/9c5df82840cd83a62b592293c2e53249ffa1e083/Sources/'
files = ['TorCore/TORController.m', 'TorCore/include/TORController.h', 'TorCore/TORCircuit.m',
         'TorCore/include/TORCircuit.h', 'TorCore/TORNode.m', 'TorCore/include/TORNode.h',
         'TorCore/NSCharacterSet+PredefinedSets.m', 'TorCore/include/NSCharacterSet+PredefinedSets.h',
         'TorCore/include/TORControlCommand.h', 'TorCore/include/TORControlReplyCode.h',
         'TorCore/TORConfiguration.m', 'TorCore/include/TORConfiguration.h',
         'CTor/TORThread.m', 'CTor/include/TORThread.h', 'CTor/include/TORLogging.h']
def fetch(name):
    (target / name.rsplit('/', 1)[1]).write_bytes(urllib.request.urlopen(url + name, timeout=30).read())
with ThreadPoolExecutor(max_workers=5) as pool:
    list(pool.map(fetch, files))
PY
# The same two patches the Podfile applies to the installed wrapper.
python3 "$root/scripts/ios/patch-tor-controller.py" "$temp/wrapper"
python3 "$root/scripts/ios/patch-tor-thread.py" "$temp/wrapper/TORThread.m"
cp "$tests/module.modulemap" "$tests/Reclaim.h" "$tests/Reclaim.c" "$temp/wrapper/"
arch=$(uname -m)
for source in "$temp"/wrapper/*.m; do
  clang -arch "$arch" -fobjc-arc -c "$source" -I "$temp/wrapper" -I "$slice/Headers" \
    -o "$temp/objects/$(basename "$source").o"
done
clang -arch "$arch" -c "$temp/wrapper/Reclaim.c" -I "$temp/wrapper" -o "$temp/objects/Reclaim.o"
libtool -static -no_warning_for_no_symbols -o "$temp/libTorWrapper.a" "$temp"/objects/*.o
swiftc -swift-version 5 -emit-library -emit-module -module-name XauXatCore \
  "$adapters/SimpleXStub.swift" -emit-module-path "$temp/XauXatCore.swiftmodule" -o "$temp/libXauXatCore.dylib"
swiftc -swift-version 5 -parse-as-library -I "$temp" -I "$temp/wrapper" -L "$temp" -lXauXatCore \
  -Xlinker -rpath -Xlinker "$temp" "$adapters/AppAdapters.swift" \
  "$root/apps/ios/Shared/Model/EmbeddedTorManager.swift" \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" \
  "$tests/Harness.swift" "$temp/libTorWrapper.a" "$archive" -lz -framework CFNetwork \
  -o "$temp/reclaim" >"$temp/build.log" 2>&1 || { cat "$temp/build.log" >&2; exit 1; }

# Each run keeps Tor's state in its own empty home, never in the user's.
for mode in unpatched patched; do
  mkdir "$temp/home-$mode"
  echo "Socket reclaim, $mode recovery:"
  CFFIXED_USER_HOME="$temp/home-$mode" "$temp/reclaim" "$mode" >"$temp/$mode.log" 2>&1 || {
    grep -a '^reclaim: ' "$temp/$mode.log" || tail -20 "$temp/$mode.log"
    exit 1
  }
  grep -a '^reclaim: ' "$temp/$mode.log"
done
