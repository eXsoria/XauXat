#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$SCRIPT_DIR"

if [ "$#" -ne 1 ] || [ "${#1}" -ne 62 ] || ! printf '%s' "${1:-}" | grep -Eq '^[a-z2-7]{56}[.]onion$'; then
  echo "Usage: $0 <v3-service-hostname.onion>" >&2
  exit 1
fi
fingerprint=$(docker compose exec -T ntf sh -c 'cat "${NTF_SERVER_CFG_PATH:-/etc/opt/simplex-notifications}/fingerprint"' </dev/null)
address="ntf://$fingerprint@$1:8443"
encoded=$(printf '%s' "$address" | base64 | tr -d '\n')

printf 'Notification server: %s\n' "$address"
printf 'XAUXAT_NTF_SERVER_B64 = %s\n' "$encoded"
