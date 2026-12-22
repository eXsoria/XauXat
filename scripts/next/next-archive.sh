#!/bin/bash
# This runner has no distribution credentials. The app builds from the public revision.
set -euo pipefail
[[ "$XAUXAT_BUILD_NUMBER" =~ ^[1-9][0-9]{0,3}$ ]]
root="$PWD"
cd next-source
test "$(git rev-parse HEAD)" = "$NEXT_SHA"
test "$(git rev-parse HEAD^{tree})" = 0372267ba34eb1befea015f71b9eb5e8570c1fac
rustup toolchain install 1.100.1 --profile minimal --target aarch64-apple-ios
cargo +1.100.1 fetch --locked
python3 -B "$root/scripts/next/next-package.py" prepare "$RUNNER_TEMP/operators.json"
python3 -B ci/prepare_ios_access.py --commit "$NEXT_SHA" --operators "$RUNNER_TEMP/operators.json" \
    --confirm-reviewed --build "$XAUXAT_BUILD_NUMBER"
cd ios
archive="$RUNNER_TEMP/Next.xcarchive"
xcodebuild -quiet -project XauXatNext.xcodeproj -scheme XauXatNext -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$RUNNER_TEMP/DerivedData" \
    -archivePath "$archive" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    XAU_APP_ID=pt.exsoria.xauxat XAU_SHARE_ID=pt.exsoria.xauxat.share \
    INFOPLIST_KEY_CFBundleDisplayName=XauXat CURRENT_PROJECT_VERSION="$XAUXAT_BUILD_NUMBER" archive
app="$archive/Products/Applications/XauXatNext.app"
python3 -B ../ci/check_ios_access.py "$app" --commit "$NEXT_SHA"
for file in XauOperators.json XauAccess.json; do
    cmp -s "XauXatNext/$file" "$app/$file"
done
test -z "$(git status --porcelain --untracked-files=all)"
for file in PrivacyInfo.xcprivacy TorNotices.txt RustNotices.txt RustLibraryNotices.html Assets.car; do
    test -s "$app/$file"
done
cmp -s "$app/XauXatLicense.txt" ../LICENSE
plutil -lint "$app/PrivacyInfo.xcprivacy" "$app/Frameworks/TorRuntime.framework/Info.plist"
xcrun lipo "$app/Frameworks/TorRuntime.framework/TorRuntime" -verify_arch arm64
xcrun otool -L "$app/XauXatNext" | grep -F 'TorRuntime.framework/TorRuntime'
python3 -B "$root/scripts/next/next-package.py" strip "$app"
# Transfer only the unsigned app without access inputs or provisioning material.
COPYFILE_DISABLE=1 tar -cf "$RUNNER_TEMP/unsigned.tar" -C "$archive/Products/Applications" XauXatNext.app
echo "digest=$(shasum -a 256 "$RUNNER_TEMP/unsigned.tar" | cut -d ' ' -f1)" >> "$GITHUB_OUTPUT"
