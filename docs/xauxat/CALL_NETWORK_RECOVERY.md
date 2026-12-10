# In-call network recovery (iOS)

Base: `codex/360-calls`. Branch: `xauxat/call-network-recovery`.

## Why there is no ICE restart

A WebRTC ICE restart needs a new offer/answer exchange. The SimpleX core
accepts `x.call.offer` and `x.call.answer` only while a call is being set up
(`CallInvitationSent` / `CallInvitationReceived` / `CallOfferSent`). A second
offer during `CallNegotiated` is rejected with a call-state error, by XauXat and
by any current SimpleX client. Adding renegotiation would need a protocol and
core change on both ends, so it is out of scope for the app.

`x.call.extra` (ICE candidates) is accepted in `CallOfferSent` and
`CallNegotiated` in both directions. Recovery therefore uses the mechanism the
protocol already supports.

## How a call survives a network change

1. `RTCConfiguration.continualGatheringPolicy = .gatherContinually`. When the
   device moves between Wi-Fi and mobile data, libwebrtc allocates a new TURN
   relay over the new interface. Calls are relay-only, so only relay candidates
   are produced.
2. `IceCandidates.sendRemaining` (from `codex/360-calls`) forwards every new
   local candidate for the whole call as call extra info over SMP and Tor. The
   other side adds it with `addIceCandidate`.
3. ICE moves `connected → disconnected → (checking) → connected/completed`.
   `XauXatIceRecovery` treats `disconnected` after a successful connection as a
   recovery window:
   - the call is not ended, and `disconnected` is not reported to the core, which
     would record the call as ended (`codex/360-calls`);
   - the call view shows **reconnecting…** (`Call.reconnecting`);
   - re-entering `checking` does not run the first-connection media setup again,
     which previously reset the speaker to the earpiece mid-call;
   - on `connected` or `completed`, the relay info is refreshed, the label is
     cleared and the recovery time is logged (`ice.recovered.ms=` with call
     timing enabled).
4. If no pair works, libwebrtc reports `failed` after `iceInactiveTimeout`
   (30 s) and the call ends as before. Recovery is therefore bounded.

Only aggregate state and a duration are logged. No candidate, address or
contact data is logged.

## Limits

- Both ends need this behaviour. A peer that ends its call on its own
  `disconnected` (older XauXat builds, current upstream SimpleX iOS) still hangs
  up, and the core's `x.call.end` then ends the call here.
- Audio is silent while the new relay is allocated and its candidate travels
  over SMP and Tor. Expect several seconds, depending on Tor latency.
- The candidate exchange depends on the messaging route. If Tor is also
  recovering, the call can reach `failed` first.

## Verification

`python3 scripts/ios/test-call-ice-recovery.py` compiles the production policy
and replays setup, Wi-Fi to mobile, `completed` after recovery, flapping, failed
recovery, setup failures and close. It also checks that the delegate does not
report `disconnected` or end on it. CI runs it in the `call-ice-recovery` job.

Physical check, required before release: two iPhones on XauXat, an audio call
over Wi-Fi, then switch one device to mobile data (Wi-Fi off) and back. Expect
**reconnecting…**, audio back without ending, the speaker setting unchanged and
one call entry with the full duration. Repeat with airplane mode for 5 s (should
recover) and 40 s (should end after `failed`).
