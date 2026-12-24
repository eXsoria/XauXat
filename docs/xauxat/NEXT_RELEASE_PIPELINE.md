# Next internal TestFlight release

Candidate source: 4144248d3b35a63e50cd89f6f113b257378a5291 (tree 694b3d8a7358ce3968cf6909bb860f7c4b953ac0).
The source remains pinned in the workflow and package builder. Change both and the tree guard only after reviewing a new revision. The pinned source is the merged public main revision from Next PR #416, including the deletion label and group integration fixture corrections. The archive verifies it is an ancestor of public main. Validate before upload. This is the existing XauXat app, not a separate installation.

The unsigned macOS archive includes Rust, Swift, TorRuntime, the pinned WebRTC and LZString packages, Share and the independently built NotificationService. The original repository reconstructs the reviewed SMP/XFTP resources and configures the public NTF endpoint from Release.xcconfig before signing. No Next scripts run on the signing runner. No account keys, push credentials, TURN credentials or shared container rights are added to the notification extension. No default TURN credentials are bundled; testers configure their own authorized TURN servers in Settings.

Existing distribution certificate, app, Share and NSE App Store provisioning profiles and App Store Connect key are required. App and Share need group.pt.exsoria.xauxat; only the main app needs production APNs. The NSE uses its own default Keychain entitlement only. The existing NTF/APNs service must support the Next protocol, including the generic fallback payload. Actual device behavior requires validation; reuse of bundle ID and App Group is not a migration or rollback guarantee.

Run the existing workflow with operation=validate and an unused build number; this does not upload. Review license/operator authorization, Apple signing/validation and export compliance for this revision before separately requesting upload. The old 374 exemption must not be copied. If Apple requires compliance review, complete it in App Store Connect and verify internal availability; do not retry an accepted upload blindly. The existing internal-group guard is unchanged.

## One-time internal release request

The explicit `docs/xauxat/release-requests/internal-376-377.json` push to `xauxat/main` starts the existing Next TestFlight workflow for build 376, and the original TestFlight workflow for build 377 only after 376 succeeds and the exact main push iOS CI passes. The manual workflows remain available. No other main pushes trigger this release request; failed jobs may be retried after reviewing the failed checks and Apple's build status. The existing App Store preflight refuses used or older build numbers.
