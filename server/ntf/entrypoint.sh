#!/bin/sh

set -eu

: "${NTF_PUBLIC_HOST:?NTF_PUBLIC_HOST is required}"
: "${NTF_DATABASE_URL:?NTF_DATABASE_URL is required}"
: "${APNS_KEY_FILE:?APNS_KEY_FILE is required}"
: "${APNS_KEY_ID:?APNS_KEY_ID is required}"
: "${APNS_TEAM_ID:?APNS_TEAM_ID is required}"
: "${APNS_APP_BUNDLE_ID:?APNS_APP_BUNDLE_ID is required}"

if [ "$APNS_APP_BUNDLE_ID" != "pt.exsoria.xauxat" ]; then
  echo "APNS_APP_BUNDLE_ID must be pt.exsoria.xauxat" >&2
  exit 64
fi

if [ ! -r "$APNS_KEY_FILE" ]; then
  echo "APNs signing key is not readable" >&2
  exit 66
fi

if [ -n "${NTF_SOCKS_PROXY:-}" ] \
  && ! printf '%s\n' "$NTF_SOCKS_PROXY" | grep -Eq '^([0-9]{1,3}[.]){3}[0-9]{1,3}:[0-9]{1,5}$'; then
  echo "NTF_SOCKS_PROXY must be an IPv4 address and port, such as 172.30.250.2:9050" >&2
  exit 64
fi

export NTF_SERVER_CFG_PATH=${NTF_SERVER_CFG_PATH:-/etc/opt/simplex-notifications}
export NTF_SERVER_LOG_PATH=${NTF_SERVER_LOG_PATH:-/var/opt/simplex-notifications}

mkdir -p "$NTF_SERVER_CFG_PATH" "$NTF_SERVER_LOG_PATH"

ini="$NTF_SERVER_CFG_PATH/ntf-server.ini"

if [ ! -f "$ini" ]; then
  ntf-server init \
    --fqdn "$NTF_PUBLIC_HOST" \
    --database "$NTF_DATABASE_URL"
fi

# The server reaches a relay that has only a .onion address through this
# proxy. The setting is written on every start because the file in the
# config volume outlives the image.
if [ -n "${NTF_SOCKS_PROXY:-}" ]; then
  tmp="$ini.socks"
  cp -p "$ini" "$tmp"
  if grep -q '^\[SUBSCRIBER\]' "$ini"; then
    sed \
      -e '/^\[SUBSCRIBER\]/,/^\[/{
/^# Set on every start from NTF_SOCKS_PROXY/d
/^[[:space:]]*socks_proxy[[:space:]]*[=:]/d
/^[[:space:]]*socks_mode[[:space:]]*[=:]/d
}' \
      -e "/^\[SUBSCRIBER\]/a\\
# Set on every start from NTF_SOCKS_PROXY.\\
socks_proxy = $NTF_SOCKS_PROXY\\
socks_mode = onion
" "$ini" > "$tmp"
  else
    {
      cat "$ini"
      printf '\n[SUBSCRIBER]\n# Set on every start from NTF_SOCKS_PROXY.\nsocks_proxy = %s\nsocks_mode = onion\n' "$NTF_SOCKS_PROXY"
    } > "$tmp"
  fi
  mv -f "$tmp" "$ini"
fi

exec ntf-server start
