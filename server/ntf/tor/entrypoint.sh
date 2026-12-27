#!/bin/sh

set -eu

: "${TOR_SOCKS_ALLOW:?TOR_SOCKS_ALLOW is required}"

# The notification server only uses this proxy for .onion relays, so the
# port refuses every other destination and every client outside the
# network it shares with that server.
exec tor \
  --DataDirectory /var/lib/tor \
  --SocksPort "0.0.0.0:9050 OnionTrafficOnly" \
  --SocksPolicy "accept $TOR_SOCKS_ALLOW" \
  --SocksPolicy "reject *" \
  --ClientOnly 1 \
  --Log "notice stdout" \
  "$@"
