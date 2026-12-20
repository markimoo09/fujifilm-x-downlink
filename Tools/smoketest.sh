#!/bin/sh
# Builds the bridge + vendored libraries for macOS and runs the smoke test.
# Usage: Tools/smoketest.sh [camera-ip] [xapp|legacy]
# PORT=<n> for a camera on another port (vcam), VERBOSE=1 for libpict's log.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${TMPDIR:-/tmp}/downlink-smoketest"
mkdir -p "$OUT"
clang -O1 -g -w \
  -I"$ROOT/Vendor/libpict" -I"$ROOT/Vendor/libfuji" -I"$ROOT/App/Bridge" \
  "$ROOT"/Vendor/libpict/*.c "$ROOT"/Vendor/libfuji/*.c "$ROOT"/App/Bridge/*.c \
  "$ROOT/Tools/smoketest.c" -o "$OUT/smoketest"
exec "$OUT/smoketest" "$@"
