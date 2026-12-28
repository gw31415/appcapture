#!/bin/sh
set -eu
cd "$(dirname "$0")"
export APP_CAPTURE=1
exec ./bridge/package.sh
