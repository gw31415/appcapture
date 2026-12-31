#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
external/bridge/build.sh
name=AppCapture
xcrun clang++ -std=c++20 -fobjc-arc -O2 -mmacosx-version-min=15.0 -arch arm64 \
    -DAPP_CAPTURE=1 -Ivendor/clap/include -framework AppKit \
    -framework Security -framework CoreAudio external/bridge/Test.mm -o build/external/bridge-test
build/external/bridge-test "build/external/$name.clap/Contents/MacOS/$name"
