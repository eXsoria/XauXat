#!/bin/bash
# This runner has no distribution credentials. The app builds from the public revision.
set -euo pipefail
[[ "$XAUXAT_BUILD_NUMBER" =~ ^[1-9][0-9]{0,3}$ ]]
root="$PWD"
cd next-source
test "$(git rev-parse HEAD)" = "$NEXT_SHA"
test "$(git rev-parse HEAD^{tree})" = 543498c858854b12f2910d5f626102730d2a92cc
# The reviewed fix must be merged into the public Next main branch before release.
# Fetch only public refs on the unsigned runner, then check ancestry.
git fetch --no-tags origin refs/heads/main:refs/remotes/origin/main
if ! git merge-base --is-ancestor "$NEXT_SHA" refs/remotes/origin/main; then
    echo "Pinned Next source is not in public main. Merge the reviewed source PR or update the pin." >&2
    exit 1
fi
# Print only repository status on error, not network inputs or build secrets.
trap 'git status --short --untracked-files=all >&2 || true' EXIT
# Xcode creates project-local SwiftPM metadata even for showBuildSettings.
# Resolve and validate it before the source preparation's clean-tree guard.
python3 -B "$root/scripts/next/next-spm.py" prepare "$PWD"

rustup toolchain install 1.100.1 --profile minimal --target aarch64-apple-ios
cargo +1.100.1 fetch --locked
python3 -B "$root/scripts/next/next-package.py" prepare "$RUNNER_TEMP/operators.json"
python3 -B ci/prepare_ios_access.py --commit "$NEXT_SHA" --operators "$RUNNER_TEMP/operators.json" \
    --confirm-reviewed --build "$XAUXAT_BUILD_NUMBER"
python3 -B "$root/scripts/next/next-spm.py" verify "$PWD"
cd ios
archive="$RUNNER_TEMP/Next.xcarchive"
xcodebuild -quiet -project XauXatNext.xcodeproj -scheme XauXatNext -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$RUNNER_TEMP/DerivedData" \
    -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    -archivePath "$archive" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    XAU_APP_ID=pt.exsoria.xauxat XAU_SHARE_ID=pt.exsoria.xauxat.share \
    INFOPLIST_KEY_CFBundleDisplayName=XauXat CURRENT_PROJECT_VERSION="$XAUXAT_BUILD_NUMBER" archive
app="$archive/Products/Applications/XauXatNext.app"
python3 -B ../ci/check_ios_access.py "$app" --commit "$NEXT_SHA"
for file in XauOperators.json XauAccess.json; do
    cmp -s "XauXatNext/$file" "$app/$file"
done
python3 -B "$root/scripts/next/next-spm.py" verify "$(cd .. && pwd -P)"
for file in PrivacyInfo.xcprivacy TorNotices.txt RustNotices.txt RustLibraryNotices.html Assets.car; do
    test -s "$app/$file"
done
cmp -s "$app/XauXatLicense.txt" ../LICENSE
plutil -lint "$app/PrivacyInfo.xcprivacy" "$app/Frameworks/TorRuntime.framework/Info.plist"
xcrun lipo "$app/Frameworks/TorRuntime.framework/TorRuntime" -verify_arch arm64
xcrun otool -L "$app/XauXatNext" | grep -F 'TorRuntime.framework/TorRuntime'
# Compile the isolated notification service without distribution credentials.
# The signed-only local embed phase is intentionally not invoked.
xcodebuild -quiet -project XauXatNext.xcodeproj -target NotificationService \
    -configuration Release -sdk iphoneos ARCHS=arm64 \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    XAU_NSE_ID=pt.exsoria.xauxat.notification-service \
    CURRENT_PROJECT_VERSION="$XAUXAT_BUILD_NUMBER" \
    CONFIGURATION_BUILD_DIR="$RUNNER_TEMP/NotificationProducts" \
    OBJROOT="$RUNNER_TEMP/NotificationIntermediates" SYMROOT="$RUNNER_TEMP/NotificationBuild" build
service="$RUNNER_TEMP/NotificationProducts/NotificationService.appex"
test -x "$service/NotificationService"
test ! -e "$app/PlugIns/NotificationService.appex"
/usr/bin/ditto "$service" "$app/PlugIns/NotificationService.appex"
xcrun lipo "$app/PlugIns/NotificationService.appex/NotificationService" -verify_arch arm64
if xcrun otool -L "$app/XauXatNext" | grep -F 'WebRTC.framework/WebRTC'; then
    test -f "$app/Frameworks/WebRTC.framework/WebRTC"
    xcrun lipo "$app/Frameworks/WebRTC.framework/WebRTC" -verify_arch arm64
fi
python3 -B "$root/scripts/next/next-spm.py" verify "$(cd .. && pwd -P)"
python3 -B "$root/scripts/next/next-package.py" strip "$app"
# Transfer only the unsigned app without access inputs or provisioning material.
COPYFILE_DISABLE=1 tar -cf "$RUNNER_TEMP/unsigned.tar" -C "$archive/Products/Applications" XauXatNext.app
echo "digest=$(shasum -a 256 "$RUNNER_TEMP/unsigned.tar" | cut -d ' ' -f1)" >> "$GITHUB_OUTPUT"
trap - EXIT
