#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
external/bridge/build.sh
name=VirtualMix
if [ "${APP_CAPTURE:-0}" = 1 ]; then name=AppCapture; fi
xcrun clang++ -std=c++20 -fobjc-arc -O2 -mmacosx-version-min=15.0 -arch arm64 \
    -DAPP_CAPTURE="${APP_CAPTURE:-0}" -Ivendor/clap/include -framework AppKit \
    -framework Security -framework CoreAudio external/bridge/Test.mm -o build/external/bridge-test
build/external/bridge-test "build/external/$name.clap/Contents/MacOS/$name"
