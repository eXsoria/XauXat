# Foreground Tor readiness and stale SMP sessions (iOS)

Base: `codex/360-tor`. Branch: `xauxat/tor-foreground-readiness`.

## Slow relay connection right after opening

On every return to the foreground, the recovery manager invalidates the Tor
lease and `EmbeddedTorManager` re-verifies the route with a SOCKS stream to a
preset onion SMP relay before the core may resume.

Before this change, a runtime that had already verified a route in this process
gave that stream up to three attempts in one 32-second window. The first attempt
could use the whole window. Tor keeps `status/circuit-established=1` while its
guard TCP connection is silently dead, for example after iOS suspended the app
long enough for a NAT mapping to expire, or after an interface change. The
stream then hangs. Tor learns about the dead connection only through its own
keepalives and TCP retransmission, which can take minutes. The app waited
32 seconds, then ran the existing repair (`DisableNetwork=1`, new loopback
listener, `DisableNetwork=0`). The repair reconnects to the guard and normally
verifies in a few seconds. Messaging stayed blocked for the whole time.

Now a warm re-check (previously verified runtime, established circuit, no repair
yet in this attempt) gets one stream and 12 seconds. A failure goes straight to
the same repair, which keeps the full 32-second window. Cold startup, early
demand after dormancy, and post-repair checks are unchanged. The repair uses the
same Tor process and guard, and the SOCKS listener stays unpublished until the
new route is verified, so anonymity and the fail-closed route do not change.

Measured reference (build 360, one sample): after 31 s in the background the
route verified 0.457 s after the app became active. A healthy warm check is far
below the 12-second limit.

Expected effect when the guard connection is dead: about 12 s plus the repair
instead of 32 s plus the repair.

## Sessions that look connected but are dead

TCP keep-alive in `NetCfg` acts on the socket the core opens, and over SOCKS
that is the loopback connection to Tor. It never tests the remote path. The only
end-to-end liveness check is SMP `PING`.

In simplexmq `efaad8e` (`Client.hs`, `monitor`), a session is dropped only after
`smpPingCount` (3) consecutive timed-out commands **and** at least 15 minutes
(`recoverWindow`, hard-coded) since the last received data. XauXat forced
`smpPingInterval` to 1200 s, so the third ping, and the drop, came after about
60 minutes. Until then, the core reported the subscription as active, the chat
header showed no pending state, and incoming messages on that queue did not
arrive.

`NetCfg.proxyDefaults.smpPingInterval` is now 300 s. Three pings then span
15 minutes, so a dead session is dropped and resubscribed at the core's own
floor (about 15.5 minutes) instead of about 60. Shorter intervals would add
pings without detecting sooner. Getting below 15 minutes needs a simplexmq
change.

Returning from the background already reconnects all relays, so this mainly
covers a session that dies while the app stays open.

## IPv6-only networks (DNS64/NAT64)

Tor clients default to `ClientUseIPv6 0`: guard and directory connections use
the relays' IPv4 addresses from the consensus, dialled as literals. On an
IPv6-only network, iOS translates IPv4 only for names it resolves, not for
literals passed to BSD sockets, so these connections fail and bootstrap never
completes. Tor Browser has the same stall
([tor-browser#41742](https://gitlab.torproject.org/tpo/applications/tor-browser/-/issues/41742)).
Some mobile carriers and NAT64 hotspots are IPv6-only, and App Review tests on
NAT64.

`NetworkObserver` now passes `path.supportsIPv6 && !path.supportsIPv4` with each
online path change. `EmbeddedTorManager` starts Tor with `ClientUseIPv6 1`, and
with `ClientUseIPv4 0` when the path is IPv6-only. On a later path change, the
live runtime gets one `SETCONF ClientUseIPv4=… ClientUseIPv6=1` before
networking is re-enabled for the route check, and only when the value changed.
On dual-stack paths Tor keeps preferring IPv4 for entry connections
(`ClientPreferIPv6ORPort auto`), so behaviour there is unchanged. Guard
selection still follows Tor's own reachability filter.

## Route probe across two operators

The route check succeeded only if one of two SimpleX Chat relays (smp8, smp9)
answered through Tor. Because routing is fail-closed, an outage of those two
servers blocked all messaging, even to the user's other relays, while Tor itself
worked. The check now also tries two Flux preset relays (`allPresetServers` in
`Operators/Presets.hs`, same port policy) 3 seconds later, in the same time
budget. A healthy first operator still answers before the second starts, so
the usual cost is unchanged. In CI, `scripts/ios/verify-tor-probe-relays.py`
checks the probe's addresses against `Presets.hs`.

## Network observer thread safety

`NetworkObserver` read `ChatModel.chatInitialized`, main-thread state, from its
own dispatch queue. The check now runs on the main thread together with the
other model updates. The native `apiSetNetworkInfo` call still runs on the
observer queue, in path order.

## Not changed: decisions for the product owner

- **Onion endpoints for SMP relays** (`OnionHosts.prefer`). Each reconnect to an
  onion relay needs a rendezvous circuit (six hops), which is the main cost after
  the Tor route itself. Using the public hostname through a Tor exit is
  typically faster. The user IP stays hidden either way, and SMP's TLS identity
  pinning prevents exit interception. The exit, however, learns which relay is
  used. This is a security policy choice and was left as is.
- **Reconnect all relays on every foreground.** Upstream SimpleX does not do
  this. After a suspension, the sockets behind SOCKS are often dead and nothing
  detects that quickly (see above), so the reconnect stays.

## Verification

- `scripts/ios/test-tor-recovery.sh`: new
  `warmRouteCheckHandsSilentStreamToRepair` (healthy warm route keeps its
  listener without repair; a silent warm stream leads to exactly one repair with
  the full window, and only the verified listener is published). It fails when
  the warm check is removed.
- `addressFamiliesFollowThePath`: an IPv6-only path starts Tor without IPv4
  guards; a later dual-stack path changes the live runtime once before
  networking resumes, and an unchanged path sends nothing. The network observer
  test checks that an IPv6-only path reaches Tor. The SOCKS fixture test checks
  that the second operator opens the route after its delay when the first never
  replies. Each new check fails when its change is removed.
- Physical check, IPv6-only: share a NAT64 network from a Mac (System Settings >
  Sharing > Internet Sharing, "Create NAT64 Network") and launch XauXat cold on
  it. Before this change, bootstrap is expected to stall.
- Physical check: two iPhones on the same build. Background one for 10+ minutes
  on mobile data, reopen, and send to it. Compare the Tor diagnostics
  (`probe_failed`, `repair`, `ready` timestamps) and the time to first received
  message with build 360. Repeat with Wi-Fi to mobile handover while open.
