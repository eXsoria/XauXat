# Connection status row on the home screen (iOS)

Base: `xauxat/main` (Build 377). Branch: `ui/connection-status-banner`.

## The overlap in Build 377

`ContentView` attached the status banner to `XauXatHomeView` with
`.safeAreaInset(edge: .top, spacing: 0)`. The home view hosts its own
navigation stack (`NavStackCompat`), and an inset applied from outside does not
move content hosted inside that stack. The header stayed where it was and the
banner was drawn over it.

Measured in a simulator harness that nests the views the same way:

| Device, iOS | Banner (y) | Header (y) | Covered |
| --- | --- | --- | --- |
| iPhone 17, 26.3 | 62 to 89 | 62 to 110 | 27 of 48 pt |
| iPhone 16, 18.1 | 59 to 86 | 59 to 107 | 27 of 48 pt |

The covered band holds the top half of the XauXat mark and of the QR and new
conversation buttons.

## Layout

`XauXatConnectionStatusLayout` is a `VStack(spacing: 0)` with the status row
above the home view. The row is a sibling of the navigation stack, so the stack
is given the remaining height and lays out its header, conversations and tab bar
inside it. Nothing is offset per device: the row's height comes from its text,
and the top inset comes from the safe area.

With no status the row is absent and the home view starts at the safe area, as
before.

The row is a rounded card (14 pt continuous corners, 14 pt from the screen
edges) with 16 pt leading padding, 12 pt above and below the text, 10 pt between
icon and text, and a minimum height of 44 pt. `Retry` has a 44 by 44 pt target.
At accessibility text sizes the message and `Retry` stack vertically. The card
uses `thinMaterial`; with Reduce Transparency or Increase Contrast it uses the
solid `XauXatPalette.surface` and a stronger border.

Colours come from `XauXatPalette` and `xauXatChampagne`. The `Retry` label uses
`palette.ivory` because champagne text on the light background is about 3.5:1,
below the 4.5:1 needed for text of that size.

## States

`XauXatConnectionStatus.current` derives the row from the values the old
banner read (`chatModel.chatRunning`, `tor.hasCurrentRoute`,
`chatModel.networkInfo.online`, `tor.requiresRelaunch` and `tor.state`) and
from `tor.refreshingConnection`. `XauXatConnectionStatus.route` decides whether
an attempt is running. `ContentView` only names the Tor state for it, in a
`switch` with no default.

| Condition, in order | Row | Border | Retry |
| --- | --- | --- | --- |
| No network | Offline | static | no |
| Chat running and Tor route current | none | | |
| `tor.requiresRelaunch` | The embedded Tor process stopped. Close XauXat completely and reopen it. | static | no |
| Retry in progress | Connecting to Tor | moving | disabled |
| `tor.state` is `.failed` | Private connection unavailable | static | yes |
| `tor.state` is starting, bootstrapping or verifying | Connecting to Tor | moving | yes |
| `tor.state` is `.ready` or `.stopped`, a refresh is running | Connecting to Tor | moving | yes |
| `tor.state` is `.ready` or `.stopped`, no refresh is running | Connecting to Tor | static | yes |

`.ready` reaches this table only when the route is not current, for example
after it was invalidated and before the next refresh starts. Nothing is being
attempted then, so the border does not move.

The texts are the existing localized strings. No string was added.

`Retry` calls `allowStartupAuthentication()`, `retryStartupAuthenticationNow()`
and the `refreshConnection` closure that `SimpleXApp` passes to `ContentView`.
That closure does nothing unless the app is in the foreground with a network;
if there is no current route it calls `EmbeddedTorManager.refreshConnection()`,
tells the recovery manager when that fails, and resumes the chat once a route
exists. While it is pending the button is disabled and a second tap does
nothing.

## Border highlight

The base border is a 1 pt champagne stroke at 34% opacity. While the border
moves, a gradient band (45% of the row's width, between 110 and 240 pt) crosses
the row from left to right in 1.9 s and repeats. The band is masked to the 1 pt
stroke, so only the border changes. It is one `offset` animation; no layout
dimension is animated and no timer runs.

The band exists only while `animatesBorder` is true: the status is an active
attempt, the row is on screen, the scene is active and Reduce Motion is off.
The row does not count as on screen while `ContentView` draws one of its own
full-screen views over the home screen: the opening cover, the call view, the
unlock screen, the vault PIN or the passcode setup.
When any of those changes the band view is removed, which ends the animation.
It is not an indicator of progress and has no state of its own.

Over 20 s on an iOS 26.3 simulator (Apple Silicon host) the harness app used
0.66 s of CPU with the band moving, 0.08 s with a static row and 0.09 s with no
row. These are simulator figures; device figures were not taken.

## Appearing and leaving

A row that says "Connecting to Tor" and replaces nothing waits 0.4 s before it
appears, so a route that is confirmed within that time shows no row. Every other
change is shown at once: a failure is never delayed, and a row that is already
visible changes text immediately. The delay does not alter the status; if the
connection is still not ready after 0.4 s the row appears with the real state.

The row fades in and out over 0.25 s, or without animation under Reduce Motion.
VoiceOver announces the offline, unavailable and relaunch texts when they
appear. A text is announced once while the row stays up: a retry that fails
into "Private connection unavailable" again is not announced again, and a
different problem is.

The home screen is removed while the app is locked. When it is mounted again, a
row that was showing before is brought up to date without animation or delay,
and one left over from before a connection is dropped. A row that was not
showing follows the rules above.

The row's background extends under the side safe areas, so a phone in landscape
shows no strip of another colour beside it.

## Checks

`bash scripts/ios/test-connection-banner.sh` slices the production declarations
out of `ContentView.swift`, `XauXatHomeView.swift` and the style files and runs:

- 128 host checks of `XauXatConnectionStatus`: the status for each input, what
  each Tor state counts as, retry availability, when the border moves, the
  presentation delay, the step that waits and shows a row (with the wait
  injected, including a cancelled one), the row to start from when the screen
  is mounted again, and what is announced;
- five UI tests on an iPhone 14 Pro and an iPhone SE (3rd generation) simulator
  in a fixture that nests the header inside a navigation stack and tab view as
  the home screen does. They check that the row ends above the header and above
  both header buttons, that both buttons still receive taps, that the row and
  its text sit below the status bar and inside the screen, that `Retry` is at
  least 44 pt and inside the row, that it is disabled during a retry (a failed
  route with a retry running, which the app shows as connecting), that the
  header returns to the safe area when the row leaves and to the same place when
  it comes back, that scrolling and changing tab do not move the row or header,
  that an open conversation's navigation bar stays below the row, and the same
  in Portuguese at the largest accessibility text size.

Screenshots of each state are exported to `CONNECTION_BANNER_TEST_OUTPUT` and
uploaded by the `connection-banner` CI job.

## Not covered

- No physical device run. Notch and Dynamic Island behaviour was checked on
  simulators only.
- `.stopped` is shown as "Connecting to Tor" with a static border, as the old
  banner's text did. Whether that state can last long enough to be seen in
  normal use was not measured.
- "On screen" is the row's `onAppear` and `onDisappear`, `scenePhase` and the
  full-screen views `ContentView` itself draws. A row under a sheet that another
  view presents still counts as on screen.
- The fixture turns named app states into rows with the app's own rules, and
  the header's height is read from its layout. `ContentView`'s own lines (the
  `switch` over the Tor state, the list of covers, the retry guard) are compiled
  with the app but not run by a check.
- Landscape, the covers and the remount after unlocking were not rendered in a
  simulator.
- Languages other than English and Portuguese were not rendered.
