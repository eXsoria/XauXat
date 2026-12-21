# XauXat Plus on iOS

XauXat Plus uses StoreKit 2. Build 3 temporarily includes Plus for every installation, including App Store and TestFlight Release builds, so the beta can be tested before the subscription product is configured. StoreKit remains implemented underneath and can become the authorization source again by disabling `XauXatPlusConfiguration.includedInBuild`.

## Product configuration

Create an auto-renewable monthly subscription in App Store Connect with this default product ID:

`pt.exsoria.xauxat.plus.monthly`

Set the Portuguese storefront price to EUR 2.99 per month. StoreKit supplies the localized display price shown by the app.

The app reads the product ID from the `XAUXAT_PLUS_PRODUCT_ID` Xcode build setting through `XauXatPlusProductID` in the app Info.plist. CI, another scheme, or another configuration can override that build setting without changing Swift code. A process environment value with the same name overrides it for local automated testing.

## Entitlement behavior

- Active and grace-period subscriptions authorize Plus features.
- A cancelled subscription remains active until its verified expiration date.
- Expired or revoked transactions do not authorize Plus features.
- Unverified transactions never grant access.
- Restore Purchases calls `AppStore.sync()` only after the user explicitly requests it.
- `XauXatPlusAuthorizing.isAuthorized(for:)` is the single authorization boundary for Plus features and can be replaced by a test double.
- While `XauXatPlusConfiguration.includedInBuild` is enabled, every build authorizes Plus without a purchase.

## Free-plan presentation

Plus is required to create new paid protections. Users can still authenticate to manage existing locks, hidden conversations, protected profiles and configured Decoy or Duress PINs. The settings rows for hidden conversations and protected profiles remain available even when empty. Identity counts exclude hidden profiles.

Expiry, revocation, missing purchases and verification failures leave both storage environments, PINs, local preferences, protected profiles and invite policies intact. When access is unavailable, an open shared vault locks and the optional failed-attempt erase policy falls back to locking. Restoring Plus requires no data migration. Explicit deletion, Duress PIN actions and independent invitation expiry still follow their own rules.

## Local purchase testing

The Settings tab exposes **XauXat Plus**. While access is bundled, it reports **Included in this build** and hides purchase and restore controls.

To test the purchase flow itself, run a Release configuration against a StoreKit Configuration file with the same product ID, an auto-renewable monthly period, and a EUR 2.99 price. Select it in the Run scheme under Options. Do not commit Apple account credentials or signed transaction material.
