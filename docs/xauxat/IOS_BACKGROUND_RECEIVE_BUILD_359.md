# iOS background message reception on build 359

Two direct-message QA runs on iOS build 359 tracked relay acceptance, storage on the recipient and the delivery receipt at the sender. In the first run, the phone recorded the message about 20 seconds after creation. In the repeat, a generic notification appeared after 35 seconds. The recipient's local message record remained unconfirmed, and the sender still showed only relay confirmation after 31 minutes 45 seconds.

All times below are relative to the creation of the corresponding message on the simulated sender. The recipient ran the official build on a physical phone.

## First run

| Elapsed | Observation |
| ---: | --- |
| 0 s | The sender created the test message. |
| ≈3 s | The recipient's message details showed this time under **Sent at**. |
| ≈20 s | The same item showed this time under **Received at**. |
| 18 min 33 s | The sender's item carried this last-update time when a complete delivery receipt was observed. |

The phone displayed both item timestamps with one-second precision. The recorded interval from **Sent at** to **Received at** was 17 seconds. The sender's receipt update followed the local receive timestamp by about 18 minutes 13 seconds. Its host spent 17 minutes 16 seconds asleep during the full 18-minute-33-second interval (93.1%). The phone was unavailable for live observation during this send. The time of notification presentation and the time the phone transmitted the receipt are unknown.

## Repeat with the recipient suspended

The same QA conversation was used for one new message. The recipient app was suspended at send time. The baseline check saw no notification from the app. The recipient operator sent no reply and made no manual reconnection. The sender host recorded no sleep during the repeat.

| Elapsed | Observation |
| ---: | --- |
| 4.8 s | Last-update time on the sender's item when its state showed relay confirmation. |
| 7.3 s | First process sample that showed the recipient's Notification Service Extension running. |
| 26.6 s | First direct read of the sender's relay-confirmed state. |
| 35.3 s | First observation of a new generic app notification. Its visible contents did not identify the test message. |
| 17 min 36 s | The observation window ended and the operator requested foreground activation. |
| 17 min 57 s | The verified QA conversation became visible after unlock. |
| 31 min 07 s | The final search for the new message ended without a visible match. |
| 31 min 45 s | The sender's item still showed relay confirmation. No recipient delivery receipt was observed. |

The recipient's native chat search found the exact earlier message both before and after the final search for the new one. The UI exposed no explicit empty-result indicator. Accessibility reported zero visible cells even for the successful control searches, so its cell count cannot establish that the chat contained zero matches. The chat header displayed **Waiting for relay** at both checks, about 30 minutes 31 seconds and 31 minutes 23 seconds after creation.

The extension sample establishes that the extension ran. The generic notification records what the observer could see. Neither establishes when this particular message reached local storage. The repeat leaves recipient storage and the return receipt unresolved. These observations do not distinguish a client, Tor or relay cause, and cover build 359 only.

## Earlier iOS audit results and release checks

These observations put the incoming-message trial in context. The call tests used TestFlight 0.0.1 (359), commit `02794be`, on one physical iPhone with a simulator as its peer. The text and voice-note tests used a separately signed development build 360 with an earlier native messaging archive.

### What the earlier trials established

| Test | Observation | Limit |
|---|---|---|
| Incoming call, 359, app in normal background | A system call alert appeared 14.68 s after the simulator queued the invitation. From answering, ICE connected in 4.11 s, the phone displayed the connected state in 5.13 s, and RTP flowed in both directions in 5.61 s. | One control call. RTP establishes packet flow. Acoustic intelligibility needs a listening test. |
| Incoming call, 359, app removed from the app switcher | Generic system call alerts appeared after 17.85 s and 31.74 s in two answered trials. The simulator received no offer during the following 102.09 s and 88.15 s respectively. The app was reopened and unlocked during the second trial. | The alert and the failure to negotiate were separately observed. The failing internal stage remains unknown. |
| Text and voice notes, combined development build 360 | With the intermediate relay preference set to Always, text reached the destination in 0.665 s from phone to simulator and 4.346 s in reverse. Voice-note downloads completed 10.055 s and 5.454 s after send respectively. Both players decoded a signal and reached the end. | One sample per direction on separate device clocks. A later post-resume voice-note trial stopped at authentication before recording began. The tested variant lacked production APNs and the notification extension. |
| Tor after resume, development build 360 | After 30.970 s in the background, the route was verified 0.907 s after the return began (0.457 s after the app became active). The incoming control text arrived in 0.803 s. | One sample with an existing session. Cold-start latency and cellular handover require separate measurements. |
| Long chat list, draft scroll fix | On the draft revision, a 260-point vertical drag beginning on a row left the 40-chat list stationary. The simulator suite passed 7 of 9 cases there and 9 of 9 after the follow-up change. | Covers vertical scrolling, search, opening a chat and horizontal actions on a simulator. Physical-device touch and VoiceOver still need verification. [Scroll PR](https://github.com/eXsoria/XauXat/pull/218) |

### Release checks

- Exercise incoming-only delivery on two physical iPhones running the same distribution-signed candidate. Use both directions, an idle recipient, Home and an open chat, short and long background intervals, authentication after lock, Wi-Fi, cellular and handover. Capture the initial state before a send, manual recovery or relaunch. Record the generic system alert, local creation of the exact synthetic item and sender receipt as separate observations.
- With production APNs enabled, test call presentation, answer, signaling, ICE, bidirectional audio and the end action. Compare ordinary background, system termination and removal from the switcher. Verify Bluetooth routing and audible remote audio. The call-progress UI has separate component coverage. [Call setup](https://github.com/eXsoria/XauXat/pull/225) · [Call progress](https://github.com/eXsoria/XauXat/pull/217)
- Verify actual relay recovery and completed attachment downloads after resume. For the native proxy retry, build the patched arm64 core and repeat the delivery test on a distribution-signed device. The earlier development timings use the previous core. [Proxy retry](https://github.com/eXsoria/XauXat/pull/220) · [Tor recovery](https://github.com/eXsoria/XauXat/pull/224)
- For a profile that opens with empty history, prepare two synthetic chats with known local item counts. Unlock offline, switch between the chats and return from background. Record store opening, query completion and rendered counts. This separates missing local history from pending network delivery.
- On physical audio routes, interrupt a recording, resume it and verify that releasing the control opens the preview. Test cancellation separately. For a masked call, change the preset or route and check at the receiving end that a processing failure never passes original microphone audio. The packaged model and host audio tests cannot establish this property on every device.
