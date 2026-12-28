#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
: "${NOTARY_PROFILE:?notarytool keychain profile required}"
name=VirtualMix
id=dev.amas.virtualmix.external
if [ "${APP_CAPTURE:-0}" = 1 ]; then
    name=AppCapture
    id=dev.amas.appcapture.external
fi
CODE_SIGN_IDENTITY=- external/bridge/test.sh
RELEASE=1 CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-Developer ID Application}" external/bridge/build.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
zip="$tmp/$name-CLAP-macos-arm64.zip"
ditto -c -k --keepParent --noextattr "build/external/$name.clap" "$zip"
ditto -x -k "$zip" "$tmp/check"
bundle="$tmp/check/$name.clap"
codesign --verify --strict --deep -R="anchor apple generic and certificate leaf[subject.OU] = \"P5X9736J6B\" and identifier \"$id\"" "$bundle"
build/external/bridge-test "$bundle/Contents/MacOS/$name"
xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait --output-format plist > "$tmp/result.plist"
plutil -p "$tmp/result.plist"
test "$(plutil -extract status raw "$tmp/result.plist")" = Accepted
codesign --verify --strict --deep --check-notarization "$bundle"
xcrun stapler staple "$bundle"
ditto -c -k --keepParent --noextattr "$bundle" "$tmp/stapled.zip"
mv "$tmp/stapled.zip" "$zip"
ditto -x -k "$zip" "$tmp/final"
final="$tmp/final/$name.clap"
codesign --verify --strict --deep --check-notarization "$final"
xcrun stapler validate "$final"
syspolicy_check distribution "$final"
shasum -a 256 "$zip"
mv "$zip" build/
