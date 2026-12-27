#!/bin/sh
# Build the notarized Apple Silicon archive for AppCapture.
set -eu
cd "$(dirname "$0")/.."
test "$(uname -m)" = arm64
profile=${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile}
identity=${CODE_SIGN_IDENTITY:-Developer ID Application}
export APP_CAPTURE_NO_TIMESTAMP=0
CODE_SIGN_IDENTITY=- driver/test.sh
AC_TEST_HAL=1 ./test.sh
CODE_SIGN_IDENTITY="$identity" ./test-signed.sh
# build.sh seals the signed libraries into Info.plist. Never re-sign the app.
CODE_SIGN_IDENTITY="$identity" ./build.sh
scripts/verify.sh build/AppCapture.app --developer-id
# The tests leave an ad hoc driver. Sign the release copy with a secure timestamp.
driver=driver/build/AppCapture.driver
codesign --force --options runtime --timestamp --sign "$identity" "$driver"
codesign --verify --strict --all-architectures \
    -R='anchor apple generic and certificate leaf[subject.OU] = "P5X9736J6B" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$driver"
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
stage="$temp/AppCapture"
mkdir -p "$stage/scripts"
ditto --noextattr build/AppCapture.app "$stage/AppCapture.app"
ditto --noextattr "$driver" "$stage/AppCapture.driver"
cp LICENSE "$stage/"
cp scripts/install-driver.sh "$stage/scripts/"
touch "$stage/scripts/require-developer-id"
"$stage/scripts/install-driver.sh" --verify-only
zip="$temp/AppCapture-macos-arm64.zip"
ditto -c -k --keepParent --noextattr "$stage" "$zip"
ditto -x -k "$zip" "$temp/check"
expanded="$temp/check/AppCapture"
test -f "$expanded/scripts/require-developer-id"
cmp scripts/install-driver.sh "$expanded/scripts/install-driver.sh"
"$expanded/scripts/install-driver.sh" --verify-only
for item in AppCapture.app AppCapture.driver; do
    diff -qr "$stage/$item" "$expanded/$item"
    codesign --verify --deep --strict --all-architectures "$expanded/$item"
done
xcrun notarytool submit "$zip" --keychain-profile "$profile" --wait --output-format plist > "$temp/notary.plist"
plutil -p "$temp/notary.plist"
test "$(plutil -extract status raw "$temp/notary.plist")" = Accepted
mv "$zip" build/
shasum -a 256 "build/AppCapture-macos-arm64.zip"
