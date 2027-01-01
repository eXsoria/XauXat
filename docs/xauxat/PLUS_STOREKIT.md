# XauXat Plus on iOS

The app and share extension ship with bundled access disabled. New and upgraded installations, including TestFlight, start on the Free plan unless StoreKit supplies a verified current subscription. TestFlight purchases use Apple's sandbox. Do not promise existing beta testers a transfer of an included subscription.

## Product and release checks

- Configure one auto-renewable monthly subscription, `pt.exsoria.xauxat.plus.monthly`, in the XauXat Plus subscription group. Check the Release value of `XAUXAT_PLUS_PRODUCT_ID` and the exported `XauXatPlusProductID`. Keep the shared fallback identifier aligned with the app and extensions. An environment override exists for local tests.
- Select actual pricing, territories, localizations and tax category in App Store Connect. The sample price is for local testing only. The paywall presents the localized StoreKit price only when the requested monthly product is returned. An unavailable catalog offers retry and restore.
- Verify the paid apps agreement, tax and bank details. Include review screenshots, working Terms of Use and Privacy Policy links both in the app and in store metadata. Submit the first subscription with a new app version. Demonstrate the ongoing value of the included protections and the tested effects of expiry in review notes.
- No XauXat account, external checkout, voucher, receipt upload or server-side entitlement database is required by this flow. Apple handles billing. Never collect signed purchase material or chat identifiers for review evidence.

## Entitlement behavior

- After the operator agreement the app starts one transaction listener. Startup, foreground, purchase, restore and transaction updates recheck current entitlements. Only opening the Plus screen or asking it to retry fetches the catalog. Only a user-requested restore calls `AppStore.sync()`.
- A verified, non-revoked entitlement for this SKU grants Plus, including billing grace. Missing, expired, revoked or unverified rights do not. A cancelled subscription can remain active until expiry. An unknown renewal status or an elapsed original date cannot be advertised as a future renewal.
- A recheck retains the previous state until the next entitlement snapshot. A slower response cannot overwrite a newer check. The app schedules another local check at expiry, periodically for exceptionally long waits and every minute during grace. It also checks on foreground after suspension.
- The PIN prompt and share extension independently read current verified rights. Existing protections remain manageable after expiry. Neither plan transitions nor store errors delete content, reset PINs, reveal hidden profiles or authorize a wipe. An open shared vault locks when access is lost. A paid erase-on-failed-attempts setting falls back to locking. Explicit deletion, duress actions and independent invitation expiry retain their existing semantics.
- The App Store subscription management link lets people review or cancel billing. Deleting a local profile does not cancel the subscription. Restoring purchases restores access, not lost chat data.

## Test procedure

Run `python3 scripts/ios/test-storekit.py` on macOS with Swift. This builds the production model with deterministic fake transactions, tests the shared configuration and verifies the paywall wiring. `--static` runs only the cross-platform source and catalog checks. Keep `test-pin-keypad.py`, `test-free-vault.py` and the kill-switch tests in the release suite.

For local testing add `apps/ios/Tests iOS/Plus.storekit` to Xcode without target membership and select it under **Run → Options → StoreKit Configuration**. Never select this file in the release scheme or include it as a product resource. Repeat with no configuration selected in an Apple sandbox environment and then TestFlight.

| Scenario | Expected observation |
| --- | --- |
| Clean install and update from 383 | No bundled access. Existing protected data and PINs survive. |
| First install, no network consent | No product lookup or purchase. |
| Catalog unavailable, foreign SKU or annual period | No quoted price and no purchase button. Retry and restore remain available after acceptance. |
| Localized price, confirmation and dismissal | Correct monthly total and terms. Cancelling leaves the current grant unchanged. |
| Ask to Buy, approval and interrupted delivery | No early grant. Approval or relaunch delivers only verified rights. |
| Revalidation with shared vault open | A valid subscriber stays in the vault during checks. |
| Cancel, renewal, billing retry, grace, expiry in foreground | Only current rights authorize new paid operations. No fictitious renewal date. |
| Refund, revocation or lost rights | Shared vault relocks. Existing protections can still be managed. No automatic deletion. |
| Reinstallation, another eligible device, share extension and offline return | Restore via the purchasing Apple Account. No profile substitution or unintended local data migration. |
| Existing hidden profiles, decoy, duress and invitation revocation | No regression in either storage scope, before and after restoring Plus. |

Record the build, iOS version, storefront, scenario and outcome without transaction payloads. Validate sandbox behavior and physical devices separately from automated tests.

## Apple references

- [Auto-renewable subscriptions](https://developer.apple.com/app-store/subscriptions/)
- [First subscription submission](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-in-app-purchase)
- [Current entitlements](https://developer.apple.com/documentation/storekit/transaction/currententitlements)
- [Completing a transaction](https://developer.apple.com/documentation/storekit/transaction/finish())
- [Subscription management](https://developer.apple.com/documentation/storekit/handling-subscriptions-billing)
