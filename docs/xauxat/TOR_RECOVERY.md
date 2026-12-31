# Embedded Tor readiness and recovery

The app previously reused `Ready` whenever its Tor thread was still alive. This
did not establish that the SOCKS socket or route still worked after suspension
or a network change. Relay reconnects also did not reapply a replacement dynamic
port. Separately, the HTTP route probe parsed its first TCP read as a complete
status line, which could reject a valid fragmented response.

The main app now coalesces simultaneous starts, withdraws the old readiness flag,
checks the actual route, and publishes only the verified loopback port. Existing
control sockets are checked and reopened if necessary. After bounded probe
failures, one controlled repair closes/recreates the loopback SOCKS listener and
re-enables networking in the existing Tor runtime. It does not enable a direct
route or start a second C-Tor instance. The only configuration reload is the
one that replaces a reclaimed control listener, described under
[Reclaimed loopback listeners](#reclaimed-loopback-listeners). A terminated C runtime
produces a clear reopen-app error instead of attempting unsafe in-process re-entry.

The pinned framework's GETINFO/circuit helpers can consume a 650 status event
as an invalid command response. The manager now matches its own bounded control
replies and ignores asynchronous events, while still observing bootstrap/circuit
progress. Releasing a stale control socket deliberately avoids the framework's
`disconnect()` method, which sends SHUTDOWN to Tor. An interrupted repair is
also recoverable: after reauthentication, networking is re-enabled before
waiting for a circuit again.

Startup has a four-minute overall deadline. Local control setup and initial
authentication have their own timeouts. Once the authenticated controller
starts observing the circuit, the bootstrap watchdog times progress. Received
data counts as progress: when the percentage has not risen for 25 seconds, the
watchdog declares a stall only if Tor's received-bytes total
(`GETINFO traffic/read`) has also grown by less than 512 bytes, or is unknown. A
startup verification round shares 32 seconds across up to three probes. A
pending connection can use the remaining time, while explicit failures can
retry. A re-check of a route this process already verified (after resume or a
path change) gets one probe instead, ended by silence rather than by a fixed
12 seconds: under 512 bytes received within 5 seconds starts the repair, first
contact lets the probe use the 32-second window, and an unknown total keeps the
12-second limit; see [TOR_FOREGROUND_READINESS.md](TOR_FOREGROUND_READINESS.md). One controlled
repair can start a new round within the overall deadline.
Expired and superseded probes cannot publish readiness. The manual diagnostic
uses a 30-second probe by default.

The chat core receives the current verified configuration before app resume and
relay reconnect. Active Wi-Fi/mobile connectivity changes trigger revalidation
through the existing network observer. The diagnostics button remains usable
when the route is unhealthy, so it can retry/recover instead of being disabled.

The route probe opens parallel SOCKS connections through the local Tor listener
to two preset messaging relay onion addresses. The first successful SOCKS
connection completes the check. It sends no chat data. Authenticated SMP
sessions and message delivery are separate steps.

## Regression checks

`bash scripts/ios/test-tor-recovery.sh` compiles the actual manager/probe on macOS.
Control-plane adapters simulate stale readiness/control sockets, one repair with
a replacement listener, persistent failure, concurrent callers, deadline races,
late callbacks, manual failure and a terminated runtime. Real loopback-only
Network.framework SOCKS peers exercise fragmented HTTP, destination refusal,
malformed replies, timeout and cancellation. They never forward to the Internet.
Adapters do not prove interoperability with the actual Tor control server: the
full iOS build and physical checks below remain required.

On two physical iPhones, record the build and exact error (without chat content)
and verify: cold bootstrap; foreground after suspension; Wi-Fi/mobile switching;
offline then online; manual retry; delayed and normal message delivery. Confirm
that all traffic still uses Tor and that relays recover with the current dynamic
port. Compare several relays if the SOCKS destination fails. A network blocking
Tor or an unavailable individual relay cannot be fixed by restarting the app;
bridges/censorship circumvention are not introduced by this change.

The reported incident included repeated app restarts without recovery. These
changes fix observable code defects, but the incident's root cause remains
unconfirmed until the physical test and exact error distinguish the failing stage.

## Reclaimed loopback listeners

iOS can reclaim the sockets of a suspended app. For the embedded Tor that means
its SOCKS listener, its control listener and the app's control connection. The
listeners are non-blocking, so Tor sees no event and no error: it keeps
tracking both dead sockets, its periodic listener check only reopens listeners
that are missing from its list, and the port file keeps naming a port that
refuses every connection.

The manager could already rebuild the SOCKS listener, but only through the
control port. With the control listener gone, every automatic and manual retry
ended in `control_socket_refused`, and only a new app process, with new
listeners, recovered. That is the "stuck until force quit" report.

A reload of an unchanged configuration does not help either: Tor matches the
configured `auto` port to the listener it already tracks. A reload that names
another port makes Tor open it, close the old listener and rewrite the port
file. So the runtime now reads its control listener from an app-owned file in
the backup-excluded Tor directory (`xauxat-torrc`, one line, `ControlPort
auto`) instead of the command line, which would override the file on every
reload. Every other option stays on the command line and is applied again by a
reload.

When the port file names a port that refuses three connections in a row, the
manager picks a free loopback port, writes `ControlPort 127.0.0.1:<port>` and
sends the process the reload signal (SIGHUP). It then accepts only that port,
authenticates with the unchanged cookie and runs the existing repair once,
because the SOCKS listener and the guard connections were reclaimed with it. A
reload returns Tor to its startup options, so the address families of the
current path are sent again before networking is re-enabled.

Limits and safeguards:

- One reload per attempt. If Tor has not moved the listener after 20 more
  polls, the attempt fails with the same `control_socket_refused` as before and
  the recovery coordinator backs off; a later attempt uses the replaced
  listener or asks again. The repair of the SOCKS listener stays owed across
  that failure and runs once the replaced listener authenticates. An attempt
  that replaces a waiting one (a Retry tap) names its own port and signals
  again; Tor acts on the file as it is then.
- The signal is raised only while a handler is installed. Its default action
  terminates the process, so a runtime that is not handling it is never
  signalled. Tor's event loop puts back the disposition it found when it
  tears down, so the manager sets the signal to ignored before it starts
  Tor, unless something already handles it. A teardown between the check and
  the signal then finds it ignored, never at its default. Under a debugger
  LLDB may stop on SIGHUP; continue, or run `process handle SIGHUP -s false`.
  If a device journal shows `controlRebuild unavailable` while Tor is
  running, its event loop is not installing a handler there, and this guard
  is what to look at.
- If the chosen port is taken before Tor binds it, Tor rejects the reload and
  stops. That reaches the existing reopen-app error, which is where the old
  behaviour ended anyway.
- The listener stays on loopback with cookie authentication. No port is
  written to the diagnostic journal, which records `controlRebuild` only.
- Nothing here opens a direct route. The published SOCKS port is withdrawn
  for the whole attempt and only the probed replacement is published.

`bash scripts/ios/test-tor-socket-reclaim.sh` reproduces this on macOS with the
production manager, the pinned wrapper and engine (Tor 0.4.9.17), a real
circuit and the production route probe. It reclaims the process's sockets with
`pid_shutdown_sockets`, the kernel call iOS uses, three times on one runtime.
It is a manual check because it needs a network that reaches Tor. Measured
with it: without the reload every foreground check failed after 2 seconds with
`control_socket_refused` and nothing published; with it each one was ready
again in 1.6 to 1.9 seconds, against 6 to 28 seconds for a cold start in the
same runs. In a separate run with only the engine, neither port had recovered
70 seconds after the reclaim. Restarting Tor inside the process was rejected:
the second restart aborted in Tor's worker-thread startup.

`ControlListenerRebuildTests.swift` covers the manager's side with the
adapters: one rebuild per suspension on the same runtime, a reclaim before the
first authentication, an unanswered and an unavailable reload, the repair
that stays owed after an unanswered one, a retry while a reload is unanswered,
the address families, the signal guard and the signal's disposition after
start. `control-contract.py` checks the reload itself
against a real Tor without Internet access: an unchanged reload keeps the
listener, a changed one moves it, the cookie and the command-line options
survive, and both listeners stay on loopback. Neither can reclaim sockets the
way iOS does, so the device check remains required: keep the app in the
background for 30 seconds, 2, 10 and 30 minutes, with the device locked and
unlocked, return to it and confirm that the banner clears without a force quit.
In the exported diagnostics a recovered resume shows `controlRebuild` followed
by `repair` and `ready`.

## Coordinated and selective recovery

`XauXatConnectionRecoveryManager` now serializes the complete operation: select
targets, verify Tor, apply the current configuration, then reconnect the core.
Concurrent requests share work only when the operation covers their scope,
profile and network generation. A global request arriving during a selected-relay
repair waits for it instead of running alongside it. Manual retries always ask
for a fresh route check; automatic/foreground follow-up may reuse a verification
for at most 15 seconds. This lease also requires a live runtime and the managed
configuration. Path changes and suspension invalidate it, including checks still
in progress. The ordinary `ensureReady()` default remains a fresh check.
If a successful probe began before the latest invalidation, its waiters remain
pending while the manager verifies the latest generation; it cannot publish the
old result as Ready, including during foreground startup before core recovery.

Pending delivery/subscription recovery keeps the 8/20/45/90-second backoff but
selects only current-profile relays with pending subscriptions or connecting/error
sessions and no connected session. Pending subscriptions are eligible even if
other subscriptions to the same relay are active: the native reconnect command
operates at relay granularity, not individual queues. A healthy/empty snapshot
alone does not trigger a probe or reconnect. Summary failure is surfaced without
a global fallback. Each selected relay has a 15-second cooldown; a command failure
does not prevent attempts for the other selected relays. There is no periodic
NEWNYM based on elapsed retries. Core acknowledgements, queue management and
ordinary reconnects remain owned by the native core. A still-connecting session
or pending subscription first gets an observed grace window equal to the native
background connect plus command timeouts (currently 100 seconds with the forced
proxy defaults). Explicit disconnected session errors are eligible at the next
backoff check. A successful/empty snapshot clears stale stall timers; reconnects
start a new grace window, so recovery cannot repeatedly interrupt an ordinary
Tor connection attempt before its timeout.

Global recovery is retained for explicit global retry, foreground resume, a
settled network-path change, or a verified replacement SOCKS endpoint. It is
needed when old sessions reference a replaced port. The route probe and its
bounded control-plane repair remain as documented above; this change does not
remove the diagnostic dependency on Tor Project or prove every relay reachable.
The pinned simplexmq `setNetworkConfig` already reconnects all sessions when the
configuration changes. The adapter compares the actual core configuration and
reports that reconnect to the coordinator; neither recovery nor foreground adds
a second reconnect command immediately after applying it.

A successful Tor check and store activation are not the end of global recovery.
If the native reconnect command fails, or the store becomes suspended before its
final postcondition, the coordinator retains a session-retry demand even with no
outbound messages or selected chat. The retry uses the existing bounded backoff
and may reuse a recently verified Tor route; success clears it. Cancellation,
stale profile/store/network generations and blocked sessions cannot schedule it.
A selected-relay failure does not implicitly become a global retry.

The regression suite reproduces the former incoming-only stall with a verified
Tor route followed by a failed native reconnect. It does not establish that this
was the cause of a particular physical iPhone incident. A terminated C-Tor runtime
still requires a fresh app process; diagnose that separately using
`runtime_finished` and `last_failure=runtime_stopped` from the session journal.

Cold opening also includes native initialization after Tor is verified. A failure
reading the active profile, loading data or starting chat must withdraw the early
`chatInitialized` flag; otherwise foreground/manual initialization sees it as
complete and silently skips retry, while the opening view can still display its
Tor loading messages. A cached migration result does not prove that the stores
remain open after suspension. Initialization reopens the same controller's stores
before profile/data reads and remains retryable if that fails. No new profile or
Tor runtime is created by this retry. The startup suite executes the production
initializer and its real retry wrapper with failures before and after that flag.

Native pending/removed/no-subscription events also wake recovery when no chat is
selected. This event demand is independent of the selected chat's UI flag and is
scoped to the current profile, local store and network generation. It requests
only a current-profile native summary: a healthy snapshot stops the demand
without probing or resetting Tor; failed relays retain selective recovery and
their existing connection grace/cooldowns. Temporary scene inactivity retains
the signal until foreground resumes. Background, stopped/uninitialized sessions,
authentication and profile/store switches still gate native commands. Each event
has a generation, so a snapshot or accepted global reconnect that started before
a newer failure cannot clear that newer signal. Connection IDs and native error
text are not copied into the diagnostic journal.

Accepting a global reconnect, applying a replacement listener/configuration or
resuming the core does not by itself satisfy subscription recovery. That same
event demand remains until a healthy native summary confirms convergence; this
also covers a suspended incoming-only session with no further failure event.

Every accepted global reconnect now requests a fresh receive-subscription scan,
including foreground, post-unlock, manual and route/session retries. Previously
only a network-change reconnect did this. The foreground scan could finish
before its later asynchronous reconnect, and post-unlock recovery could have no
scan at all. If that global command was accepted while receive subscriptions
remained stalled, no outgoing message or new event meant no further recovery.
The scan retains the existing native connection budget and selectively repairs
failed relays until the native summary is healthy. A healthy summary stops it
without another Tor check or reconnect. `test-incoming-only-recovery.sh` runs
these empty-outbox cases against both the baseline and corrected coordinator.
This demonstrates the code defect; it does not establish a particular physical
iPhone incident's cause or validate APNs delivery.

Foreground recovery may stop at the Decoy PIN/store-selection gate. Successful
PIN/Face ID authorization and the existing authorization grace explicitly resume
recovery for an already initialized session, including the same selected store.
The post-auth hook captures the selected user/store, rechecks authorization and
foreground before its task runs, then delegates Tor/configuration/store activation
and reconnect to the coordinator. Stopped or uninitialized sessions are not
auto-started; deferred cold initialization retains its existing path. Integration
tests execute the real authentication success callback, coordinator, activation
and storage functions across pre-/post-await invalidations.

Equal NWPathMonitor snapshots leave recovery alone. On an online Wi-Fi or
cellular path with a running core, a distinct snapshot with the same IPv4/IPv6
support, in-use interface indices, other-interface usage and gateway set
increments `wifi_path_updates` or `cellular_path_updates`. It requests a
subscription check if needed, keeping the current Tor verification, session
cooldown and pending repairs. Matching hints cannot uniquely identify a
network. Two access points may share the same gateway, and cellular paths can
have empty gateway sets. Normal native recovery, selective relay repair and
the stalled-command deadline still apply. No addresses or interface identifiers
are logged.

The observer regression test replays the six path updates preceding automatic
global restarts in a build 366 cellular trace, with a pending send and unchanged
route hints. The trace records the network type only, so matching hints are
a test assumption. The test also checks that a healthy native summary clears
the scan and that interface, IP family and availability changes still recover.

When an online Wi-Fi path loses its entire gateway list but keeps the same
interface and IP family hints, the observer retains the last known path for
up to eight seconds. Repeated empty lists do not extend the deadline.
Restoring the same gateways checks subscriptions without restarting running
sessions. A different gateway, changed link hints, loss of connectivity or
expiry of the grace period goes through normal recovery. The journal only
records the kind of change. Build 383 recorded two Wi-Fi changes six seconds
apart without their cause. The observer test covers a temporary omission
as one possible cause.

Other changed route hints, offline transitions and network type changes still
invalidate freshness. Availability changes are forwarded to the core. Global
recovery waits for the new path to settle. Old monitor callbacks
are discarded. Profile/offline/epoch/cancellation checks are repeated after
awaits and before issuing relay commands. Entering background pauses the app's
automatic recovery; it resumes with pending work when the app becomes active.
This does not grant extra background execution or change the NSE's separate Tor.

## Relay stability

A global reconnect closes every relay session and restarts every subscription
over Tor, so issuing one while sessions are still connecting delays incoming
messages instead of recovering them. Two requests used to do that.

Starting the core (`startChat`) opens the sessions; the reconnect that follows
PIN/Face ID authorization then restarted them a few seconds later. `startChat`
now calls `sessionsStarted()`, and a foreground or manual global reconnect
within the 15-second cooldown of that start keeps the sessions. The route is
still verified, the configuration is still applied and a suspended core is still
resumed. A network change, a pause in the background, a replaced Tor endpoint, a
changed configuration and a route or session retry all restart the sessions as
before.

A manual reconnect (pull to refresh, the reconnect buttons) used to bypass the
cooldown, so pulling three times restarted the sessions three times. A manual
global reconnect within 15 seconds of the previous global restart now verifies
Tor again and requests a subscription scan, without a second restart. After the
cooldown it restarts the sessions. Reconnecting one chosen relay is unchanged.
Both cases record `coalesced_recent_global`.

Each relay summary sets `relayStatus` for the current profile: `stable` when no
relay needs recovery, `connecting` when one does, and `unstable` once relays
have needed recovery for 45 seconds without a healthy summary in between. While
the status is not `stable`, the scheduler reads the summary every 5 seconds
between its backoff steps. That read never reconnects and never verifies Tor; a
healthy one ends the pending scan. A network change or a pause resets the
status. The chat list shows a line for `connecting` and a notice for `unstable`,
and VoiceOver announces the notice.

The journal records `relay_totals connected= connecting= errors= subs_active=
subs_pending=` whenever those counts change, `relays_unstable count=N` when the
status becomes `unstable`, and `sessions_started` for a core start. The header
ends with `relays=unverified|stable|connecting|unstable`. Diagnostics show
`unverified` before the current context has a summary and while an otherwise
stable result awaits a new subscription scan. The chat list keeps its existing
warning thresholds. These are counts for the current
profile; no relay address is recorded.

Not verified on a device: how often real relays need more than 45 seconds over
Tor, and whether 5-second summary reads are noticeable in battery use.

## Mobile handovers and temporary route failures

A new settled path cancels the coordinator's obsolete waiter. Cancellation of
`ensureReady` detaches only that waiter; other startup callers keep their shared
attempt. If its SOCKS check belongs to the old network revision, a fresh caller
replaces that check immediately, preserving the other callers and the single
Tor runtime. It does not wait for the old socket's 30-second timeout or reset
Tor networking solely because the path changed. Mutable control commands finish
in order before a new revision starts checking. Late manual probes cannot verify
or withdraw readiness on behalf of an older network revision.

A failed route schedules foreground recovery even with an empty outbox. The
fresh global route checks back off by 2/5/10/20/45/90 seconds, with bounded jitter
and a 90-second maximum delay. Each Tor attempt retains the deadlines and single
repair described above. Successful global recovery clears this demand; ordinary
healthy relay checks still do no work. This is incoming-route recovery, not a
timer that rotates healthy circuits or resends messages. Background, offline,
profile/store changes, stopped chat and authentication gates prevent delayed
retries from issuing commands. Foreground startup failures can request the same
retry only when an initialized, unlocked chat session is available.

Cold startup also has its own bounded retry, independent of messaging or store
initialization. The network monitor starts before the first Tor bootstrap;
previously it only started after the database opened, so the first mobile path
could not participate in recovery. Monitoring is idempotent, and a newly opened
core receives the cached availability without a synthetic path change. After a
settled foreground path update, existing Tor startup callers can refresh their
stale check even when no profile exists. This does not open a database or bypass
unlock. Transient startup failures retain the app initialization completion over
at most two additional attempts (2/4-second backoff), gated on foreground and
network availability before and after the delay. All three share the original
four-minute startup budget, including backoff; a short verification lease can
reuse another caller's successful recovery during that backoff. Full bootstrap
timeouts, backup protection failure and a terminated runtime reach the existing
Retry UI directly; they do not multiply into repeated full bootstrap deadlines.

Before a circuit is established, 25 seconds without an increasing bootstrap
percentage triggers the existing single controlled repair early. Actual progress
renews this interval; repeated identical percentages do not. It stops once the
SOCKS/route verification begins and cannot request a second repair in the same
attempt. The original four-minute overall deadline remains in force. This
targets stale initial mobile connections without periodically interrupting slow
but advancing bootstraps or rotating healthy circuits.

Diagnostics add only the coarse transport (`cellular`, `wifi`, `ethernet`,
`other` or `unknown`), whether route recovery is pending, and its backoff. They
do not collect radio/cell identifiers, carrier names, interface names or IPs.
Regression checks include the actual Tor manager and coordinator together with
an unresponsive old probe, incoming-only recovery, progressive backoff, empty
outbox changes, and lifecycle/profile/store/authentication cancellation. Physical
acceptance must cover repeated Wi-Fi/mobile handovers, a brief airplane-mode
interruption and a mobile-only period with the app open and no outbound messages.
Carrier filtering and coverage loss remain possible; bridges are not included.

### Direct sends and foreground previews

The composer shows **Sending…** after one second. This timer covers the whole
operation and does not indicate which cryptographic or network stage is running.
For a non-live direct send with no files or only photos (including one-time and
Press-to-View images), recovery separately watches the
interval from native command submission to its result. If it exceeds the
interactive command timeout (normally 20 seconds on Wi-Fi, 30 on cellular),
a fresh summary showing connected sessions with no outstanding relay problems
permits one forced Tor check and global reconnect for the stalled commands.
An existing global cooldown or native connection budget still takes precedence.
The app checks that the original command is still pending after the probe.
It never resubmits the message. An already accepted send waiting for relay
confirmation does not qualify. The journal includes an aggregate direct command
count, a stall marker and elapsed seconds for slow command results.

The direct composer hands off a photo-only selection to the chat model before
preparation. Code-locked batches, live messages, edits and mixed video selections
keep their existing composer lifecycle. While a photo command is in flight,
reopening the chat shows pending status and leaves the input available. This
state is in memory only. Rejection can restore the selection, caption, quote
and viewing mode in an empty composer. With draft saving enabled it can also
occupy the last-draft slot if that slot is empty and unchanged. A new draft
takes priority. No photo, caption or destination is added to the recovery log.

Device check: send a Press-to-View photo over cellular, leave and reopen the
conversation while the command is pending, then type a new message. Verify
that the draft survives, the recipient gets only one photo, and the mode is
unchanged. Repeat with a rejected command and an empty composer, then check
that resending requires an explicit tap.

On returning from suspension, including after unlocking or retrying activation,
read chat previews from the open store without waiting for relay reconnection.
The notification extension may already have written the latest message without
a corresponding live event in the app. Discard results after a store, profile,
lock or session change. Retry once if the list changed during the read.

On device, receive a message with the app suspended, then unlock from the app
icon without tapping the notification. Verify the newest preview and unread
count on the Chats screen before opening a conversation. Repeat while a second
message arrives during unlock. For an affected direct send, check that only
one message appears and compare command timing to relay status in diagnostics.

The outbound tracker finishes at `sndSent` as well as a receipt/error status.
Thus missing delivery receipts (`Sent to relay` versus `Delivered`) do not by
themselves trigger recovery. Publishing tracker changes re-reads current state
under its lock rather than sending stale booleans to the main actor.

Private connection settings offer **Copy connection diagnostics**. The bounded
80-event in-memory journal contains app version/build, elapsed seconds, allowlisted
stages/reasons and aggregate relay counts. It includes no message/contact data,
server addresses, profile IDs, keys, IPs or raw errors, and uploads nothing.
It resets when the app process exits. An accepted reconnect command is logged as
such; it is not evidence of successful message delivery.

The macOS script also compiles the actual coordinator with injected core/route
boundaries. Checks cover shared operations, scope widening, selective targets,
cooldowns, path flaps, late results, profile changes, suspension, offline backoff,
configuration/route failures and diagnostic redaction. Physical validation must
add a healthy relay alongside a failing relay and verify that recovery does not
interrupt the healthy conversation, while messages and receipts recover in both
directions after Wi-Fi/mobile/offline/foreground transitions.

## Reported causes

When a start fails, `EmbeddedTorManager` keeps the reasons Tor reported for
that attempt. It subscribes with `SETEVENTS STATUS_CLIENT STATUS_GENERAL` and
reads two events:

- `STATUS_CLIENT BOOTSTRAP` with a `REASON`. The reason is mapped through a
  fixed list (`CONNECTREFUSED`, `CONNECTRESET`, `TIMEOUT`, `NOROUTE`,
  `IOERROR`, `RESOURCELIMIT`, `TLS_ERROR`, `IDENTITY`, `PT_MISSING`, `MISC`,
  `DONE`, `CLOCK_SKEW`; anything else is `other`) and recorded with `PROGRESS` and `COUNT`
  as bounded integers, once per reason per attempt and once more when Tor
  first recommends a warning: `tor bootstrapWarn reason=timeout progress=10 count=5`.
- `STATUS_GENERAL CLOCK_SKEW`. `SKEW` is recorded in minutes, bounded to
  ±100000: `tor clockSkew count=-185`.

`HOSTID`, `HOSTADDR`, `WARNING`, `SOURCE`, `SUMMARY` and `TAG` are never
read, so no address, fingerprint or free text from Tor reaches diagnostics or
logs.

When an attempt finally fails, one hint may be set. It changes only the text
shown; the error passed to callers, and every retry, repair and deadline
decision, are unchanged.

| Hint | Condition within the failed attempt | Shown text |
| --- | --- | --- |
| `clock_skew` | a `STATUS_GENERAL CLOCK_SKEW` of 30 minutes or more, or a `BOOTSTRAP` warning with `REASON=CLOCK_SKEW` and `RECOMMENDATION=warn` | Your device's date and time look wrong, so the private connection can't start. Turn on Set Automatically in Settings, then try again. |
| `network_blocked` | a `BOOTSTRAP` warning with its own `PROGRESS` below 15, `RECOMMENDATION=warn` and `REASON` in `CONNECTREFUSED`, `CONNECTRESET`, `TIMEOUT`, `NOROUTE` | This network appears to block the private connection. Try another Wi-Fi network or mobile data. |

Tor sends the general `CLOCK_SKEW` event only for a skew seen from a
directory authority. A skew seen on an ordinary relay connection arrives as a
bootstrap problem with `REASON=CLOCK_SKEW`. This reading comes from the
pinned binary, where the two event strings sit together in
`clock_skew_warning`; the Tor source was not consulted.

The clock hint wins when both hold. Tor reports a cause when it meets it, not
once per attempt, so a later failure without new evidence keeps the hint. A
hint is withdrawn by:

- a success, or the device going offline (either hint);
- a network change (`network_blocked` only: the next network gets its own
  verdict);
- a system clock change, `NSSystemClockDidChange` (`clock_skew` only: Tor
  reports the skew again if the clock is still wrong).

A cancellation, a stopped runtime and backup protection keep their own text.

Screens whose action can fail for other reasons too (finishing setup, pull to
refresh, the reconnect buttons) call `xauXatConnectionErrorMessage`. It applies
the hint only to an error raised by the Tor layer
(`torFailureMessage(for:)`); a refusal keeps its own sentence and a chat error
its raw description.

The diagnostics header ends with `hint=clock_skew`, `hint=network_blocked` or
`hint=none`.

Neither hint has been confirmed on a device. The thresholds are judgement
calls, and which events Tor 0.4.9.17 emits for a wrong clock or a blocking
network, and at which bootstrap percentages, still needs a device run with the
clock set a day back and one on a network that allows only ports 80 and 443.
