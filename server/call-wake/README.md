# XauXat call wake service

This service makes an iPhone ring as soon as a XauXat call starts. Each device registers its PushKit token and a set of ring keys: one for every contact who may call it, and others that nobody holds. A caller signs a ring request with that contact's key and sends it over Tor; the service verifies the signature and asks Apple to deliver a `voip` push.

It only wakes the phone. It does not carry the call, the invitation, the answer or the hang-up, it holds no messages and no contact names, and it does not replace the notification server in [`server/ntf`](../ntf/README.md). If it is down, calls still arrive through the existing notification path, without the early ring.

The only public entry is a Tor v3 onion service on the same host. The container listens on `127.0.0.1:8081` of the host and needs outbound TCP 443 to `api.push.apple.com` and `api.sandbox.push.apple.com`. It needs no inbound port and no DNS name.

The app uses this service only when its address is in the build, as described in [App configuration](#app-configuration). An empty address turns the feature off.

## First deployment

1. Copy `.env.example` to `.env` and fill in the APNs key ID and the Apple Team ID. `.env` and `secrets/` are ignored by Git.
2. Install the Apple `.p8` provider key at the path named by `APNS_KEY_FILE`, owned by the user the container runs as:

   ```bash
   cd server/call-wake
   mkdir -p secrets
   sudo install -o 65532 -g 65532 -m 0400 /path/to/AuthKey_XXXX.p8 secrets/AuthKey.p8
   ```

   The container runs as uid and gid 65532, and Compose mounts the key with the owner and mode it has on the host. A key that stays `0600` under your own account cannot be read: the container exits with status 66, `docker compose ps -a` shows it restarting, and `docker compose logs` repeats

   ```text
   xauxat-call-wake: APNS_KEY_FILE cannot be read: permission denied
   ```

   Do not solve this by making the key world-readable. Docker Desktop and Colima on macOS do not apply host ownership this way, so a local run there does not prove that the key is readable on the VPS.

3. Build and start the service:

   ```bash
   docker compose up --build -d
   docker compose ps
   ```

   The status becomes `healthy` within about half a minute. `curl http://127.0.0.1:8081/healthz` on the host prints `ok`.

The container exits with status 64 when a required variable is missing or `APNS_VOIP_TOPIC` is not `pt.exsoria.xauxat.voip`, 66 when the key file cannot be read, and 1 on other failures, such as a key that is not a P-256 PKCS#8 key.

## Onion service

Add to the host's `torrc`:

```text
HiddenServiceDir /var/lib/tor/xauxat-call-wake/
HiddenServiceVersion 3
HiddenServicePort 80 127.0.0.1:8081
HiddenServicePoWDefensesEnabled 1
```

The proof-of-work option takes effect only in a Tor built with the `pow` module; `tor --list-modules` shows whether yours is. Check the configuration, reload Tor and read the address. On Debian and Ubuntu:

```bash
sudo -u debian-tor tor --verify-config
sudo systemctl reload tor
sudo cat /var/lib/tor/xauxat-call-wake/hostname
```

Only the `hostname` file is public. From a separate Tor client, `http://<address>/healthz` should answer `ok`.

## App configuration

Set the address in `apps/ios/Release.xcconfig`, as the bare host name (56 characters followed by `.onion`, no scheme, port or path):

```text
XAUXAT_CALL_WAKE_ONION = <address>.onion
```

`scripts/ios/verify-notification-configuration.py` refuses a release whose address is not a valid onion host. Leave it empty in `Debug.xcconfig`.

## Protocol

Plain HTTP/1.1 over the onion service, which authenticates and encrypts the connection. Request bodies are JSON; failures answer `{"error":"<code>"}`. Unknown fields are rejected.

| Request | Body | Signed by | Success | Errors |
|---|---|---|---|---|
| `POST /v1/register` | `reg_key`, `token`, `env`, `push_key`, `ts`, `sig` | registration key | 201 created, 204 already registered | 400 `invalid`, 400 `stale`, 403 `bad_signature`, 503 `full` |
| `POST /v1/forget` | `token` | nobody; knowing the token is the authority | 204, also for an unknown token | 400 `invalid` |
| `POST /v1/caps` | `reg`, `ring_keys`, `ts`, `sig` | registration key | 204 | 400 `invalid`, 400 `stale`, 403 `bad_signature`, 404 `unknown_registration`, 429 `rate_limited` |
| `POST /v1/ring` | `cap`, `call`, `ts`, `sig` | ring key | 202 | 400 `invalid`, 400 `stale`, 403 `bad_signature`, 404 `unknown_cap`, 429 `rate_limited`, 502 `push_failed`, 503 `in_progress` (retry the same call after backoff) |
| `GET /healthz` | none | nobody | 200 `ok` | |

`/v1/caps` replaces all the ring keys of a device. `ring_keys` holds exactly 64, 128, 256 or 512 Ed25519 public keys, joined in strictly ascending order and encoded once. Any other size or order is `invalid`.

`push_key` is an X25519 public key. The body of a push is `{"v":1,"box":"…"}`, where the box is a fresh X25519 public key followed by the signed ring request in AES-256-GCM. The key and nonce come from HKDF-SHA256 over the shared secret (`internal/wire/box.go`). `testdata/vectors.json` has an example of each message.

Any request may also answer 404 `not_found` (unknown path), 405 `method_not_allowed`, 413 `too_large` or 500 `internal`.

## Limits

The values are constants in `internal/api/api.go` and `cmd/xauxat-call-wake/main.go`. Rate limits use sliding windows, are kept in memory and start again from zero when the container restarts.

| Limit | Value | When exceeded |
|---|---|---|
| Rings per capability (one contact) | 3 per minute, 30 per hour | 429 `rate_limited` |
| Repeat of the same capability and call | 300 s replay window | 503 while pending, 202 after success, no second push |
| Pushes to one registration | 10 per minute, 60 per hour | 429 `rate_limited` |
| Pushes, all registrations together | 60 per minute, 1200 per hour | 429 `rate_limited` |
| New registrations, all callers | 20 per minute, 300 per hour | 503 `full` |
| Sets of ring keys, one registration | 6 per minute, 30 per hour | 429 `rate_limited` |
| Sets of ring keys, all callers | 100 per minute, 3000 per hour | 429 `rate_limited` |
| Ring keys per registration | 64, 128, 256 or 512 | 400 `invalid` |
| Registrations stored | 200 000 | 503 `full` |
| Registration lifetime without renewal | 45 days, checked at start and every hour | removed with its capabilities |
| Unchanged registration | rewritten at most once an hour | 204, nothing written |
| Request body | 2048 bytes, 24 KiB for `/v1/caps` | 413 `too_large` |
| `ts` tolerance, registry requests | 300 s either way | 400 `stale` |
| `ts` tolerance, ring | less than 60 s old, at most 120 s ahead | 400 `stale` |
| APNs expiry of a push | `ts` + 60 s | Apple drops the push |

A ring that was not delivered can be retried: it leaves the replay window and does not count against the capability, but it does count against the two push limits.

The host clock must be synchronised (NTP). More than 120 s of drift makes every ring `stale`.

## APNs key rotation

The service uses the same APNs key as the notification server; follow [Credential rotation and revocation](../ntf/README.md#credential-rotation-and-revocation). Each service has its own copy of the file, so update both before revoking the old key. For this one, install the new file with the command from step 2, update `APNS_KEY_ID` in `.env` and recreate only this container:

```bash
docker compose up -d --force-recreate call-wake
```

`--force-recreate` matters: without it, Compose can leave the old container running with the old key.

## Backup and recovery

Two things are worth keeping:

- `/var/lib/tor/xauxat-call-wake/` holds the onion private key. Losing it changes the address, and the app then needs an update.
- The `call-wake-state` volume holds the registrations, including PushKit tokens. Losing it only means that devices have to register again: rings answer `unknown_cap` until they do, and calls arrive through the notification path meanwhile.

The commands below pipe each archive straight into `gpg`, so no unencrypted copy reaches the disk, and write it to `/root/xauxat-backups/`, outside the checkout. `gpg` asks for a passphrase. Keep it away from this server, and copy the `.gpg` files elsewhere.

Run them from `server/call-wake` in a root shell started with `sudo -H bash`, after this preparation:

```bash
umask 077
set -o pipefail
export GPG_TTY=$(tty)
install -d -m 0700 /root/xauxat-backups
```

`pipefail` makes a failed `tar` or `docker compose cp` show as a failed command. Do not keep an archive from a command that failed.

### Back up

```bash
tar -C /var/lib/tor -czf - xauxat-call-wake |
  gpg --symmetric --cipher-algo AES256 -o /root/xauxat-backups/call-wake-onion-$(date +%F).tar.gz.gpg
```

Stop the service while copying the state, so that the database is not being written:

```bash
docker compose stop
docker compose cp call-wake:/var/lib/xauxat-call-wake/call-wake.db - |
  gpg --symmetric --cipher-algo AES256 -o /root/xauxat-backups/call-wake-state-$(date +%F).tar.gpg
docker compose start
```

### Restore

Replace `DATE` with the date in the file name.

The onion directory has to be restored with Tor stopped, which also interrupts the other onion services on the host. Tor refuses a `HiddenServiceDir` that belongs to another user or that others can read. The owner is `debian-tor` on Debian and Ubuntu.

```bash
systemctl stop tor
gpg --decrypt /root/xauxat-backups/call-wake-onion-DATE.tar.gz.gpg | tar -C /var/lib/tor -xzf -
chown -R debian-tor:debian-tor /var/lib/tor/xauxat-call-wake
chmod -R u=rwX,go= /var/lib/tor/xauxat-call-wake
systemctl start tor
```

For the state, `-a` keeps the ownership recorded in the archive, which the service needs to open the database:

```bash
docker compose create
docker compose stop
gpg --decrypt /root/xauxat-backups/call-wake-state-DATE.tar.gpg |
  docker compose cp -a - call-wake:/var/lib/xauxat-call-wake
docker compose start
```

## Logs

The service writes one line per request with the date, time, method, route and status, for example `POST /v1/ring 202`. The route is one of the fixed paths above, or `other`. It also logs its start, how many registrations expired, and failures. It never logs tokens, identifiers or request bodies. The health check adds a `GET /healthz 200` line every 30 seconds. Read them with:

```bash
docker compose logs call-wake
```

The times of the ring lines show when calls were attempted, so the logs are timing metadata. `docker-compose.yml` keeps at most about 30 MB of them: three files of 10 MB, the oldest dropped first. That bounds the size, not the age, so with little traffic old lines stay for a long time. Recreating the container discards them.

## Privacy boundary

The service stores, for each device, its PushKit token, the APNs environment, its public registration key, the time it last registered, the public key its pushes are sealed for, and a set of public ring keys. It does not see who is calling, any contact name, the caller's address, or any content of a message or call.

What it can still tell, and how the app limits it:

- **How many contacts a device has:** only that they fit in 64, 128, 256 or 512 keys. The app fills the set with keys nobody holds, and the service cannot tell those apart until one is used to ring.
- **That one contact called twice:** a caller replaces its ring key after using it, at most once a day, so only calls within about a day share a key. When a set changes, the app replaces some of its filler keys too, so the new key of a contact is one among several.
- **When a device is rung:** this cannot be hidden from the service that rings it. Ring times are kept in memory for the rate limits and in the request log described above, never in the database.

Until a contact's app has picked up a new key, a caller may try the new and the previous key one after the other. A service that watches for this can link the two.

Apple sees that a call alert reached a device and when. The push is sealed for the device, always has the same size and shares nothing with the push before it.

Cover this metadata in the XauXat privacy policy and retention policy.

## Abuse limits and what remains

Anyone who can reach the onion service can create registrations with invented tokens. No account and no proof of a real device is asked for. The limits above bound how fast that can happen, not whether it can:

- At 300 new registrations an hour, 200 000 places fill in about four weeks, inside the 45 days before an unused registration expires. New devices then get 503 `full`; devices already registered can still renew.
- The registration, ring key and push budgets for all callers are shared. A flood can use them up, so that legitimate registrations answer 503 `full` and legitimate sets of ring keys and rings answer 429 `rate_limited`.
- An attacker can also ring its own invented tokens, which sends requests with bad tokens to Apple, up to the global push limits.

In each of these cases calls still arrive through the existing notification path. Only the early ring is lost.

Tor can defend the onion service before requests reach the container. `HiddenServicePoWDefensesEnabled 1`, set above, makes clients compete with computing work when the service is overloaded. If abuse appears, the Tor manual also offers:

- `HiddenServiceEnableIntroDoSDefense 1`, which rate limits new connections at the introduction points, for legitimate callers too;
- `HiddenServiceMaxStreams`, which caps simultaneous streams on one rendezvous circuit.

Read the entry for your Tor version (`man torrc`) before setting either one.
