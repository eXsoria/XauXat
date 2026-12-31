# iOS notification privacy and consent

XauXat starts with notifications off. The fourth onboarding step asks the user
to choose Instant, Periodic or Off, with no option preselected. Choosing Instant
or Periodic first opens the same privacy notice used in Settings. Dismissing
the notice does not select or enable that mode.

The choice is applied when the user finishes setup, after profile and PIN
creation and server-condition acceptance. Only a choice accepted in the privacy
notice can request iOS permission or register for remote notifications. Choosing
Off never requests permission. If iOS permission is denied, setup completes with
notifications Off. Existing completed onboarding is not shown again.

## Enabling notifications

Selecting Instant or Periodic in `Settings > Notifications` first shows the
privacy boundary for that mode. XauXat only asks iOS for notification
permission after the user accepts that notice. If permission is denied, the
stored notification mode remains Off.

Instant mode has the following boundaries:

- the XauXat notification server receives the APNs device token and separate
  notification queue subscriptions, but not the message queue addresses;
- this lets the notification server infer the number of queues with
  notifications enabled and approximate notification activity;
- the encrypted APNs payload contains no message text or contact identity;
- Apple can observe that the device receives pushes and their timing;
- delivery from the notification server through APNs to the device is outside
  Tor;
- after the encrypted signal arrives, the Notification Service Extension uses
  its own embedded Tor client to retrieve SimpleX data and does not fall back
  to a direct SMP or XFTP connection.

Periodic mode shares the APNs device token with the XauXat notification server,
but does not subscribe the notification server to individual message queues.
Apple still provides the wake-up path outside Tor, and iOS controls when the
background check runs.

Turning notifications off updates the stored intent immediately and removes
the registered token from the XauXat notification server through the existing
registration reconciler.

## Calls while the app is closed

An invitation alone cannot wake an app that iOS has suspended for long. A call
therefore also goes to the call wake service (`server/call-wake`), which rings
the device with a VoIP push. The feature is off in a build whose
`XAUXAT_CALL_WAKE_ONION` is empty.

A device registers only in Instant mode, with the iOS call interface on, in the
primary profile and with `Ring when XauXat is closed` on in
`Settings > Notifications`.
Otherwise it asks the service to forget its token. The option concerns being
rung: the device still rings contacts who chose to be.

- the service is reached only through the embedded Tor client and never learns
  an IP address, a profile or a queue address;
- it receives the device's VoIP token, an anonymous registration key, a push
  encryption key and a set of ring keys. The set always has 64, 128, 256 or 512
  keys. Keys that belong to nobody fill it, and several of them change with every
  update, so it shows neither the number of contacts nor which keys are theirs;
- it sees when a ring key is used, and so that some contact calls this device,
  but not who. A key that was used is replaced after a day;
- the push is sealed for the device. Apple sees that a call alert of fixed size
  reached it and when, but not its content;
- a ring is shown only if it carries the valid signature of a contact who may
  call. The text is always `XauXat call`. If no invitation follows within 90
  seconds, the call ends by itself.

Until a contact's app has passed on a new key, a caller may try the new and the
previous key one after the other. A service that watches for this can link them.
The protocol is described in [`server/call-wake`](../../server/call-wake/README.md).

## Apple capability

The NSE target requests `com.apple.developer.usernotifications.filtering` and
enables the matching silent-filtering and CallKit paths together. The Apple
Developer App ID `pt.exsoria.xauxat.notification-service` must have Notification
(NSE) Filtering enabled and its provisioning profile must be regenerated after
that change. Approval of the capability alone does not update an old profile.

`archive-testflight.sh` rejects an archive or IPA whose NSE signature or embedded
profile does not include the filtering entitlement. It also rejects missing or
inconsistent notification endpoints across the app and both extensions. An
unsigned CI build does not prove that Apple provisioning is correct.

Release builds connect to the XauXat notification service through a Tor v3
onion on port 8443. The app and both extensions share the address and CA
fingerprint in `Release.xcconfig`. The NTF client also uses this route for
existing records saved with `nft.exsoria.pt:8443` when the CA and port match.
This includes pending registrations created before the first network request.
The database and token keys are unchanged. The server still contacts APNs
over TLS. APNs signing keys stay on the server.
Debug builds keep the endpoint empty unless explicitly configured locally:
their sandbox APNs tokens cannot use the production-only APNs key.

APNs delivery, silent filtering, CallKit behaviour and the fail-closed Tor
route remain gated by the two-iPhone matrix in `IOS_NOTIFICATION_TEST_MATRIX.md`.
