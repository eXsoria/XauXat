#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
tests="$root/scripts/ios/tor-recovery-tests"
swiftc -swift-version 5 -emit-library -emit-module -module-name XauXatCore \
  "$tests/SimpleXStub.swift" -emit-module-path "$temp/XauXatCore.swiftmodule" -o "$temp/libXauXatCore.dylib"
swiftc -swift-version 5 -emit-library -emit-module -module-name Tor \
  "$tests/TorStub.swift" -emit-module-path "$temp/Tor.swiftmodule" -o "$temp/libTor.dylib"
swiftc -swift-version 5 -parse-as-library -I "$temp" -L "$temp" -lTor -lXauXatCore \
  -Xlinker -rpath -Xlinker "$temp" "$tests/AppAdapters.swift" \
  "$root/apps/ios/Shared/Model/EmbeddedTorManager.swift" \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" "$tests/Tests.swift" "$tests/ListenerRecoveryTests.swift" "$tests/ControlListenerRebuildTests.swift" "$tests/EarlyCircuitDemandTests.swift" "$tests/StartupAuthenticationTests.swift" "$tests/TrafficLivenessTests.swift" "$tests/FailureDiagnosticsTests.swift" \
  -o "$temp/tor-recovery-tests"
# The suite runs the production start path, which writes the control torrc
# under the home directory. Give it one of its own, so that two runs at once
# do not share that file and nothing is left in the user's.
mkdir "$temp/home"
for run in {1..10}; do
  echo "Tor recovery repeat $run/10"
  CFFIXED_USER_HOME="$temp/home" "$temp/tor-recovery-tests"
done
python3 "$root/scripts/ios/extract-lifecycle-tests.py" "$root" "$temp/Activation.swift"
swiftc -swift-version 5 -parse-as-library \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" \
  "$temp/SubscriptionEvents.swift" "$tests/RecoveryTests.swift" -o "$temp/coordinated-recovery-tests"
"$temp/coordinated-recovery-tests"
python3 "$root/scripts/ios/test-compose-photo-send.py"
python3 "$root/scripts/ios/test-compose-text-resume.py"

# Exercise the actual path adapter with a controlled Network module, including
# duplicate snapshots while its shared Tor verification is still in flight.
swiftc -swift-version 5 -emit-library -emit-module -module-name Network \
  "$tests/NetworkStub.swift" -emit-module-path "$temp/Network.swiftmodule" -o "$temp/libNetwork.dylib"
swiftc -swift-version 5 -parse-as-library -I "$temp" -L "$temp" -lNetwork -lXauXatCore \
  -Xlinker -rpath -Xlinker "$temp" \
  "$root/apps/ios/Shared/Model/NetworkObserver.swift" \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" \
  "$tests/NetworkObserverTests.swift" -o "$temp/network-observer-tests"
"$temp/network-observer-tests"

# Compile and execute the real app activation/session-classification functions
# with an NSE callback that can be held across lifecycle/profile changes.
swiftc -swift-version 5 -parse-as-library \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" \
  "$temp/Activation.swift" "$tests/ActivationTests.swift" -o "$temp/activation-tests"
"$temp/activation-tests"
swiftc -swift-version 5 -parse-as-library \
  "$root/apps/ios/Shared/Model/XauXatOutboundDeliveryPolicy.swift" \
  "$root/apps/ios/Shared/Model/XauXatConnectionRecoveryManager.swift" \
  "$temp/PostAuth.swift" "$temp/PostAuthAdapters.swift" "$tests/PostAuthTests.swift" \
  -o "$temp/post-auth-tests"
"$temp/post-auth-tests"
swiftc -swift-version 5 -parse-as-library \
  "$temp/InvitePolicy.swift" "$tests/InvitePolicyTests.swift" -o "$temp/invite-policy-tests"
"$temp/invite-policy-tests"

# A verified Tor route must not leave failed profile/data initialization marked
# complete. Cover retry with the same cached native controller after suspension.
bash "$root/scripts/ios/test-startup-readiness.sh"
