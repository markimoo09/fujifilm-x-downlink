#!/bin/sh
# End-to-end UI test against the vcam camera simulator, including a camera restart
# mid-session to check that the app reconnects on its own.
# Usage: Tools/run-uitests.sh <photo-folder> <simulator-udid>
# Set DERIVED_DATA=<dir> to build somewhere other than the default DerivedData.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARD="$1"; UDID="$2"
SIG="${TMPDIR:-/tmp}/darkslide-uitest-signals"
rm -rf "$SIG"; mkdir -p "$SIG"
"$ROOT/Tools/vcam.sh" "$CARD" xapp
sleep 2

# Host side of the test's handshakes.
( while true; do
    if [ -f "$SIG/restart-camera" ] && [ ! -f "$SIG/restart-camera.done" ]; then
      echo "[host] restarting camera simulator"; docker restart darkslide-vcam >/dev/null; sleep 2
      touch "$SIG/restart-camera.done"
    fi
    sleep 0.3
  done ) &
WATCHER=$!
trap 'kill $WATCHER 2>/dev/null' EXIT

BUNDLE=$(grep '^PRODUCT_BUNDLE_IDENTIFIER' "$ROOT/Config/Signing.xcconfig" | sed 's/.*= *//')
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl privacy "$UDID" grant photos-add "$BUNDLE" 2>/dev/null || true

TEST_RUNNER_DARKSLIDE_VCAM=1 TEST_RUNNER_DARKSLIDE_SIGNAL_DIR="$SIG" \
xcodebuild -project "$ROOT/Darkslide.xcodeproj" -scheme Darkslide -destination "id=$UDID" ${DERIVED_DATA:+-derivedDataPath "$DERIVED_DATA"} \
  -only-testing:DarkslideUITests test CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "Test Case|error|XCTAssert|\[host\]|TEST (SUCCEEDED|FAILED)"
echo "Screenshots: $SIG"
