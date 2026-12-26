#!/bin/sh
# Smoke checks of the call wake image: sh smoke-test.sh IMAGE
#
# Files reach the containers through "docker cp" rather than bind mounts, so the
# checks also run where the Docker daemon cannot see this machine's temporary
# directory (Colima, remote daemons).

set -eu

image=${1:?usage: smoke-test.sh IMAGE}
binary=/usr/local/bin/xauxat-call-wake
# In the state volume, the one place of the container that accepts a copy when
# the root filesystem is read-only.
key_path=/var/lib/xauxat-call-wake/apns.p8

work=$(mktemp -d)
container="call-wake-smoke-$$"

cleanup() {
  docker rm --force --volumes "$container" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

fail() {
  echo "FAIL: $*" >&2
  docker logs "$container" >&2 2>/dev/null || true
  exit 1
}

# expect_exit STATUS DESCRIPTION [docker run options...]
expect_exit() {
  expected=$1
  description=$2
  shift 2
  status=0
  docker run --name "$container" --network none \
    -e APNS_KEY_ID=SMOKE_KEY_ID -e APNS_TEAM_ID=SMOKE_TEAM_ID "$@" "$image" || status=$?
  [ "$status" -eq "$expected" ] || fail "$description: exit status $status, expected $expected"
  docker rm --volumes "$container" >/dev/null
  echo "ok: $description: exit status $expected"
}

expect_exit 64 "wrong APNs topic" \
  -e APNS_KEY_FILE="$key_path" -e APNS_VOIP_TOPIC=wrong

expect_exit 66 "missing APNs key file" \
  -e APNS_KEY_FILE="$key_path" -e APNS_VOIP_TOPIC=pt.exsoria.xauxat.voip

# A throwaway key, which the service's user (uid 65532) must be able to read.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/apns.p8" 2>/dev/null
chmod 0444 "$work/apns.p8"

# The same restrictions as docker-compose.yml. No push is sent, so no network.
docker create --name "$container" --network none \
  --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  --volume /var/lib/xauxat-call-wake \
  -e APNS_KEY_FILE="$key_path" -e APNS_KEY_ID=SMOKE_KEY_ID -e APNS_TEAM_ID=SMOKE_TEAM_ID \
  -e APNS_VOIP_TOPIC=pt.exsoria.xauxat.voip "$image" >/dev/null
docker cp "$work/apns.p8" "$container:$key_path"
docker start "$container" >/dev/null

attempts=0
until docker exec "$container" "$binary" healthcheck >/dev/null 2>&1; do
  attempts=$((attempts + 1))
  [ "$attempts" -lt 30 ] || fail "the service did not become healthy"
  sleep 1
done
echo "ok: full start: healthcheck passes"

docker stop --time 15 "$container" >/dev/null
status=$(docker inspect --format '{{.State.ExitCode}}' "$container")
[ "$status" -eq 0 ] || fail "docker stop: exit status $status, expected 0"
echo "ok: docker stop: exit status 0"
