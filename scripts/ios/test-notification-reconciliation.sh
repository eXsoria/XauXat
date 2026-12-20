#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

# Test the production reconciler on the main actor with a controlled core.
python3 - "$root/apps/ios/Shared/Model/SimpleXAPI.swift" "$temp/Registration.swift" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
start = source.index("@MainActor\nfunc refreshNotificationSettings(")
end = source.index("@MainActor\nprivate func scheduleXauXatNotificationRegistrationRetry", start)
assert "apiGetNtfToken()" not in source[start:end]
Path(sys.argv[2]).write_text("import Foundation\n" + source[start:end])
reader = source[source.index("private func readNotificationToken("):start]
Path(sys.argv[2]).with_name("Reader.swift").write_text("import Foundation\n" + reader.replace("private func", "func", 1))
PY

swiftc "$temp/Reader.swift" "$root/scripts/ios/notification-reader-tests.swift" -o "$temp/reader"
"$temp/reader"
python3 "$root/scripts/ios/extract-nse-delivery-tests.py" "$root" "$temp/Delivery.swift"
swiftc "$temp/Delivery.swift" "$root/scripts/ios/nse-delivery-tests.swift" -o "$temp/delivery"
"$temp/delivery"
swiftc "$temp/Registration.swift" "$root/scripts/ios/notification-reconciliation-tests.swift" -o "$temp/check"
status=0
"$temp/check" || status=$?

python3 - "$root/apps/ios/Shared/Model/SimpleXAPI.swift" <<'PYCODE' || status=1
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
read_start = source.index("func apiGetNtfToken(")
read_end = source.index("func apiRegisterToken(", read_start)
readback = source[read_start:read_end]
assert "chatApiSendCmdSync(.apiGetNtfToken, log: false)" in readback, "Token response must stay out of the terminal"
assert "String(describing: r)" not in readback, "Do not log raw token responses"
for command in (".apiRegisterToken(", ".apiVerifyToken(", ".apiCheckToken(", ".apiDeleteToken("):
    calls = [line for line in source.splitlines() if command in line]
    assert calls and all("log: false" in line for line in calls), f"{command} must stay out of the terminal"
delegate = Path(sys.argv[1]).parents[1].joinpath("AppDelegate.swift").read_text()
assert not any("logger." in line and "\\(verification)" in line for line in delegate.splitlines())
print("Notification token and verification logging guards passed.")
PYCODE
exit "$status"
