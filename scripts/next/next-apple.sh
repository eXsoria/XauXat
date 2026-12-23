#!/bin/bash
# Keep the API key scoped to this step. Never echo the raw Transporter output.
set -euo pipefail
umask 077
export API_PRIVATE_KEYS_DIR="$RUNNER_TEMP/next-keys"
mkdir -p "$API_PRIVATE_KEYS_DIR"
export APP_STORE_CONNECT_KEY_PATH="$API_PRIVATE_KEYS_DIR/AuthKey_$APP_STORE_CONNECT_KEY_ID.p8"
trap 'rm -f "$APP_STORE_CONNECT_KEY_PATH" "$RUNNER_TEMP/next-transport.log"' EXIT
printf '%s' "$APP_STORE_CONNECT_KEY_P8" > "$APP_STORE_CONNECT_KEY_PATH"
unset APP_STORE_CONNECT_KEY_P8
if [[ "$1" == publish || "$1" == inspect ]]; then
    python3 -B scripts/next/next-status.py "$1"
    exit 0
fi
[[ "$1" == validate || "$1" == upload ]] || exit 2
python3 -B scripts/next/next-status.py preflight
transport() {
    if ! xcrun altool "$1" -f "$RUNNER_TEMP/next.ipa" -t ios \
        --apiKey "$APP_STORE_CONNECT_KEY_ID" --apiIssuer "$APP_STORE_CONNECT_ISSUER_ID" \
        >"$RUNNER_TEMP/next-transport.log" 2>&1; then
        python3 - "$RUNNER_TEMP/next-transport.log" <<'PY'
import os, re, sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text(errors="replace").splitlines()
for line in [line for line in lines if re.search(r"ERROR|Validation failed|ITMS-", line)][-6:]:
    for key in ("APP_STORE_CONNECT_KEY_ID", "APP_STORE_CONNECT_ISSUER_ID"):
        line = line.replace(os.environ[key], "[redacted]")
    print("Transporter:", re.sub(r"https?://\S+|[A-Za-z0-9_=-]{64,}", "[redacted]", line)[:600])
PY
        exit 1
    fi
}
transport --validate-app
echo "App Store Connect validation passed"
if [[ "$1" == upload ]]; then
    python3 -B scripts/next/next-status.py preflight
    transport --upload-app
    echo "Apple accepted the upload for processing"
fi
