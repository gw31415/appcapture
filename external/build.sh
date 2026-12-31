#!/bin/sh
set -eu
cd "$(dirname "$0")"
exec ./bridge/build.sh
