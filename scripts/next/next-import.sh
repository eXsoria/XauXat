#!/bin/bash
set -euo pipefail
umask 077
keychain="$RUNNER_TEMP/xauxat-signing.keychain-db"
password=$(openssl rand -hex 24)
echo "::add-mask::$password"
python3 - <<'PY'
import os, base64
from pathlib import Path
for name, filename in [
    ('IOS_DISTRIBUTION_P12_BASE64', 'xauxat-distribution.p12'),
    ('IOS_APPSTORE_PROFILE_BASE64', 'XAUXAT_MAIN_PROFILE.mobileprovision'),
    ('IOS_SHARE_APPSTORE_PROFILE_BASE64', 'XAUXAT_SHARE_PROFILE.mobileprovision'),
    ('IOS_NSE_APPSTORE_PROFILE_BASE64', 'XAUXAT_NSE_PROFILE.mobileprovision'),
]:
    with Path(os.environ["RUNNER_TEMP"], filename).open("xb") as f:
        f.write(base64.b64decode(os.environ[name], validate=True))
PY
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 1800 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$RUNNER_TEMP/xauxat-distribution.p12" -P "$IOS_DISTRIBUTION_P12_PASSWORD" \
    -T /usr/bin/codesign -t cert -f pkcs12 -k "$keychain" >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -k "$password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain"
