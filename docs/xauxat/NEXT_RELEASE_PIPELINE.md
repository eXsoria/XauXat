# Next internal TestFlight release

Candidate source: f1cf1985388bcd01fafc52bed08e0061840f6eda (tree f41fa8c50125ec02ec51fb08f35f9fad10051974).
The source remains pinned in the workflow and package builder. Change both and the tree guard only after reviewing a new revision. Validate before upload. This is the existing XauXat app, not a separate installation.

The unsigned macOS archive includes Rust, Swift, TorRuntime, the pinned WebRTC and LZString packages, Share and the independently built NotificationService. The original repository reconstructs the reviewed SMP/XFTP resources and configures the public NTF endpoint from Release.xcconfig before signing. No Next scripts run on the signing runner. No account keys, push credentials, TURN credentials or shared container rights are added to the notification extension. No default TURN credentials are bundled; testers configure their own authorized TURN servers in Settings.

Existing distribution certificate, app, Share and NSE App Store provisioning profiles and App Store Connect key are required. App and Share need group.pt.exsoria.xauxat; only the main app needs production APNs. The NSE uses its own default Keychain entitlement only. The existing NTF/APNs service must support the Next protocol, including the generic fallback payload. Actual device behavior requires validation; reuse of bundle ID and App Group is not a migration or rollback guarantee.

Run the existing workflow with operation=validate and an unused build number; this does not upload. Review license/operator authorization, Apple signing/validation and export compliance for this revision before separately requesting upload. The old 374 exemption must not be copied. If Apple requires compliance review, complete it in App Store Connect and verify internal availability; do not retry an accepted upload blindly. The existing internal-group guard is unchanged.
