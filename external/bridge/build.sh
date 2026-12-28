#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
shasum -a 256 -c external/bridge/sdk.sha256 >/dev/null
name=VirtualMix
version=0.2.0
id=dev.amas.virtualmix
descriptors="<string>$id.receive</string><string>$id.send</string>"
if [ "${APP_CAPTURE:-0}" = 1 ]; then
    name=AppCapture
    version=0.1.0
    id=dev.amas.appcapture
    descriptors="<string>$id.receive</string>"
fi
out=build/external/$name.clap
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp vendor/clap/LICENSE "$out/Contents/Resources/CLAP-LICENSE"
cat > "$out/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleIdentifier</key><string>$id.external</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>CLAPDescriptors</key><array>$descriptors</array>
</dict></plist>
PLIST
xcrun clang++ -arch arm64 -mmacosx-version-min=15.0 -std=c++20 -Wall -Wextra -Werror \
    -DBRIDGE_VERSION="\"$version\"" -DAPP_CAPTURE="${APP_CAPTURE:-0}" -fobjc-arc -fvisibility=hidden -O2 -bundle \
    -Ivendor/clap/include -framework AppKit -framework CoreAudio -framework Security \
    -framework AVFoundation external/bridge/Plugin.mm -o "$out/Contents/MacOS/$name"
timestamp=--timestamp=none
if [ "${RELEASE:-0}" = 1 ]; then
    : "${CODE_SIGN_IDENTITY:?Developer ID required}"
    timestamp=--timestamp
fi
codesign -f --options runtime "$timestamp" -s "${CODE_SIGN_IDENTITY:--}" "$out"
codesign --verify --deep --strict "$out"
