# Call setup convergence (iOS)

Two devices setting up a call can fail at different moments. This document
describes how each failure ends the call on both of them, and what bounds a
call that receives no further signal.

## What went wrong in build 377

The callee could leave a call without the caller learning of it:

- **Answer before the chat is ready.** A call that arrives while the app is
  suspended is reported to CallKit first, and the chat and its Tor route are
  prepared afterwards. If they are not ready when the user answers, CallKit
  fails the answer. Nothing can be sent at that moment, so the caller kept
  ringing. A Tor runtime that cannot recover after a background stay
  ([TOR_RECOVERY.md](TOR_RECOVERY.md)) makes this the common case.
- **A setup step fails after the answer.** `endCallAfterSignalingFailure`
  cleared the call locally and showed "Call failed", but did not send
  `x.call.end`. A callee whose offer could not be sent stopped, and the caller
  kept ringing.
- **WebRTC rejects a step.** An error from the `start`, `offer` or `answer`
  command only showed an alert with the raw error. Both devices stayed in the
  call. An offer or answer that could not be decoded produced no response at
  all.
- **Nothing expired.** `invitationSent` had no limit, and neither had the
  states between the answer and the first ICE check. Only ICE itself fails,
  30 seconds after it started checking without a working pair.

The delivery receipt is not involved. It stops the invitation monitor, which
only reconnects relays while the invitation is in flight, and starts the
ringing tone. Neither was meant to end a call.

## How both devices reach the same end

1. **A setup failure is signalled.** `endCallAfterSignalingFailure` ends the
   call through `CallManager.endCall`, which clears it locally and sends
   `x.call.end`. If that message cannot be sent, the call still ends here and
   the limit below ends it on the other device.
2. **Failed setup commands are final.** An error from `start`, `offer` or
   `answer` ends the call with the same "Call failed" message. Errors from
   `ice` and `media` keep the call, as before. A repeated offer or answer for
   the session in progress is ignored, not failed.
3. **Every setup state has a limit**, owned by the call (`Call.armSetupDeadline`,
   `XauXatCallSetupDeadline`) and restarted when the state changes:

   | State | Limit | Result |
   | --- | --- | --- |
   | `invitationSent` | 180 s | "No answer", CallKit `unanswered`. If the invitation never reached the relay: "Call failed", CallKit `failed` |
   | `waitCapabilities`, `invitationAccepted`, `offerSent`, `offerReceived`, `answerReceived`, `negotiated` | 90 s without a change | "Call failed", CallKit `failed` |
   | `connected`, `ended` | none | |

   180 seconds is the age past which the callee no longer starts presenting
   an invitation. It counts from the relay's timestamp, so the caller's limit
   restarts once, when the relay accepts the invitation. An invitation that
   is already ringing on the callee stays up past that age, so an answer in
   the last seconds can lose to the caller's limit; the call then ends on
   both devices. 90 seconds is three times the 30 seconds that the
   slowest single step is given (starting the chat for an answer, ICE without
   a working pair), so those still decide first.

   Expiry ends the call like a failure: locally, with `x.call.end`, and with
   the ringing tone stopped. Nothing is timed while an accepted call waits for
   the app to be unlocked, or after audio has connected.
4. **A call this device already left is ended for the other one.** If
   `x.call.offer` or `x.call.answer` arrives for a contact with no call here,
   the core still holds that call and the other device is waiting. The app
   sends `x.call.end` for it. The same happens to an invitation that left
   while the user was hanging up. The core ends whichever call it holds for
   the contact, so nothing is sent while a newer call with that contact is
   active here or still ringing as an invitation.

The core accepts call messages only for the current call identifier, so a late
event from an earlier call cannot reach a newer one. The limits follow the
same rule: a limit belongs to its call and ends nothing unless that call is
still the active one.

## Unchanged

- Calls stay audio only and relay only. No route, relay or ICE policy changed.
- An app that needs its PIN does not start the chat for a call
  (`unlockRequired`). The caller's ringing limit covers that case.
- The CallKit answer still waits at most 30 seconds for the chat.
- A connected call is handled by ICE recovery
  ([CALL_NETWORK_RECOVERY.md](CALL_NETWORK_RECOVERY.md)).

## Limits

- A callee that cannot send anything is noticed by the caller only when the
  ringing limit expires, up to three minutes after the relay accepted the
  invitation.
- Both devices need this build for failures to be signalled. With an older
  callee, the caller relies on its own limits.
- The limits use the process clock. A suspended app is not ringing, and its
  limit resumes with it.

## Verification

`python3 scripts/ios/test-call-setup-convergence.py` compiles the production
limits, their owner on `Call`, the failure and expiry paths of
`CallController` and `CallManager`, the command error branch and the event
gate, and runs them on a virtual clock: unanswered ringing, late relay
acceptance, a late answer, stalled and progressing setup, repeated and late
events, failed commands, an unreachable peer and abandoned calls. CI runs it in
the `call-ice-recovery` job.

`bash scripts/ios/test-call-signaling.sh` and
`python3 scripts/ios/test-invitation-delivery.py` cover the surrounding
signalling and delivery behaviour.

Not covered by these host tests: two physical devices, CallKit's own screens,
PushKit wake-ups and audio routing.
