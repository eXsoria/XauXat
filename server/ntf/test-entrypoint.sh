#!/bin/sh

# Checks how entrypoint.sh writes the SOCKS proxy into ntf-server.ini.
# Runs the real entrypoint against a stand-in ntf-server, so it needs
# neither Docker nor the server binary.

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin"
cat > "$work/bin/ntf-server" <<'EOF'
#!/bin/sh
set -eu
case "$1" in
  init)
    # The [SUBSCRIBER] section the pinned server writes on init.
    cat > "$NTF_SERVER_CFG_PATH/ntf-server.ini" <<'INI'
[STORE_LOG]
enable = on

[TRANSPORT]
host = ntf.example.com
port = 443
websockets = off

[SUBSCRIBER]
# Network configuration for notification server client.
# `host_mode` can be 'public' (default) or 'onion'.
# host_mode = public
# required_host_mode = off

# SOCKS proxy port for subscribing to SMP servers.
# socks_proxy = localhost:9050

# `socks_mode` can be 'onion' for SOCKS proxy to be used for .onion destination hosts only (default)
# socks_mode = onion

# own_server_domains =

[INACTIVE_CLIENTS]
# TTL and interval to check inactive clients
disconnect = off
INI
    ;;
  start)
    echo started >> "$NTF_SERVER_CFG_PATH/starts"
    ;;
  *)
    exit 2
    ;;
esac
EOF
chmod 755 "$work/bin/ntf-server"
: > "$work/key.p8"

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# run <config dir> <proxy, or empty for unset>
run() {
  (
    export PATH="$work/bin:$PATH"
    export NTF_PUBLIC_HOST=ntf.example.com
    export NTF_DATABASE_URL=postgresql://ntf@postgres/ntf_server_store
    export APNS_KEY_FILE="$work/key.p8" APNS_KEY_ID=K APNS_TEAM_ID=T
    export APNS_APP_BUNDLE_ID=pt.exsoria.xauxat
    export NTF_SERVER_CFG_PATH="$1" NTF_SERVER_LOG_PATH="$1/log"
    if [ -n "$2" ]; then export NTF_SOCKS_PROXY="$2"; else unset NTF_SOCKS_PROXY; fi
    sh "$SCRIPT_DIR/entrypoint.sh"
  )
}

# Active (uncommented) values of a key inside [SUBSCRIBER], one per line.
subscriber_values() {
  sed -n '/^\[SUBSCRIBER\]/,/^\[/p' "$1" | sed -n "s/^[[:space:]]*$2[[:space:]]*[=:][[:space:]]*//p"
}

# Everything except the three lines the entrypoint owns.
unmanaged() {
  grep -v -e '^# Set on every start from NTF_SOCKS_PROXY' -e '^socks_proxy = ' -e '^socks_mode = ' "$1" || true
}

expect_proxy() {
  [ "$(subscriber_values "$1" socks_proxy)" = "$2" ] || fail "$3: socks_proxy is '$(subscriber_values "$1" socks_proxy)', expected '$2'"
  [ "$(subscriber_values "$1" socks_mode)" = onion ] || fail "$3: socks_mode is '$(subscriber_values "$1" socks_mode)', expected 'onion'"
}

# 1. First start: init, then the proxy is set and the server starts.
d="$work/fresh"; mkdir "$d"
run "$d" 172.30.250.2:9050 || fail "fresh: entrypoint exited $?"
expect_proxy "$d/ntf-server.ini" 172.30.250.2:9050 fresh
[ "$(wc -l < "$d/starts" | tr -d ' ')" = 1 ] || fail "fresh: server was not started once"
grep -q '^port = 443$' "$d/ntf-server.ini" || fail "fresh: [TRANSPORT] was changed"
grep -q '^# socks_proxy = localhost:9050$' "$d/ntf-server.ini" || fail "fresh: commented example was removed"
tail -n 1 "$d/ntf-server.ini" | grep -q '^disconnect = off$' || fail "fresh: following section was changed"

# 2. Second start with the same value leaves the file byte for byte.
cp "$d/ntf-server.ini" "$work/before"
run "$d" 172.30.250.2:9050 || fail "repeat: entrypoint exited $?"
cmp -s "$work/before" "$d/ntf-server.ini" || fail "repeat: file changed on a second start"

# 3. A new address replaces the old one.
run "$d" 10.9.8.7:9150 || fail "change: entrypoint exited $?"
expect_proxy "$d/ntf-server.ini" 10.9.8.7:9150 change
unmanaged "$work/before" > "$work/a"; unmanaged "$d/ntf-server.ini" > "$work/b"
cmp -s "$work/a" "$work/b" || fail "change: lines outside the proxy setting changed"

# 4. An existing file with hand-written values, as in a deployed volume.
d="$work/existing"; mkdir "$d"
cat > "$d/ntf-server.ini" <<'INI'
[TRANSPORT]
host = ntf.example.com
port = 443

[SUBSCRIBER]
host_mode = public
  socks_proxy=127.0.0.1:9050
socks_mode: always
own_server_domains = example.com

[INACTIVE_CLIENTS]
disconnect = off
INI
chmod 640 "$d/ntf-server.ini"
cp "$d/ntf-server.ini" "$work/before"
run "$d" 172.30.250.2:9050 || fail "existing: entrypoint exited $?"
expect_proxy "$d/ntf-server.ini" 172.30.250.2:9050 existing
grep -q '^host_mode = public$' "$d/ntf-server.ini" || fail "existing: host_mode was changed"
grep -q '^own_server_domains = example.com$' "$d/ntf-server.ini" || fail "existing: own_server_domains was changed"
[ "$(grep -c '^\[' "$d/ntf-server.ini")" = 3 ] || fail "existing: section headers changed"
[ "$(find "$d/ntf-server.ini" -perm 640 | wc -l | tr -d ' ')" = 1 ] || fail "existing: file mode changed"
[ ! -e "$d/ntf-server.ini.socks" ] || fail "existing: temporary file left behind"

# 5. Without the variable an existing file is not touched.
cp "$work/before" "$d/ntf-server.ini"
run "$d" "" || fail "unset: entrypoint exited $?"
cmp -s "$work/before" "$d/ntf-server.ini" || fail "unset: file changed without NTF_SOCKS_PROXY"

# 6. A file with no [SUBSCRIBER] section gets one.
d="$work/nosection"; mkdir "$d"
printf '[TRANSPORT]\nhost = ntf.example.com\nport = 443\n' > "$d/ntf-server.ini"
run "$d" 172.30.250.2:9050 || fail "no section: entrypoint exited $?"
expect_proxy "$d/ntf-server.ini" 172.30.250.2:9050 "no section"
run "$d" 172.30.250.2:9050 || fail "no section repeat: entrypoint exited $?"
[ "$(grep -c '^\[SUBSCRIBER\]' "$d/ntf-server.ini")" = 1 ] || fail "no section: section added twice"
expect_proxy "$d/ntf-server.ini" 172.30.250.2:9050 "no section repeat"

# 7. [SUBSCRIBER] as the last section, last line without a newline.
d="$work/last"; mkdir "$d"
printf '[TRANSPORT]\nport = 443\n\n[SUBSCRIBER]\nsocks_mode = always' > "$d/ntf-server.ini"
run "$d" 172.30.250.2:9050 || fail "last section: entrypoint exited $?"
expect_proxy "$d/ntf-server.ini" 172.30.250.2:9050 "last section"

# 8. A service name or a missing port is refused before the server starts.
for bad in tor:9050 172.30.250.2 localhost:9050 '172.30.250.2:9050 x' '[::1]:9050'; do
  d="$work/bad"; rm -rf "$d"; mkdir "$d"
  cp "$work/before" "$d/ntf-server.ini"
  status=0
  run "$d" "$bad" 2>/dev/null || status=$?
  [ "$status" = 64 ] || fail "invalid '$bad': exit status $status, expected 64"
  [ ! -e "$d/starts" ] || fail "invalid '$bad': server was started"
  cmp -s "$work/before" "$d/ntf-server.ini" || fail "invalid '$bad': file changed"
done

if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "entrypoint SOCKS proxy checks passed"
