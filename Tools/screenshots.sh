#!/bin/sh
# Screenshot tour of every screen against the vcam camera simulator.
# Usage: Tools/screenshots.sh <photo-folder> <simulator-udid> [out-dir]
# Set DERIVED_DATA=<dir> to build somewhere other than the default DerivedData.
# A card with a few dozen multi-megabyte photos gives the best shots (a grid that scrolls,
# a transfer slow enough to catch mid-way).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARD="$1"; UDID="$2"; OUT="${3:-$ROOT/docs/screenshots}"
SIG="${TMPDIR:-/tmp}/darkslide-screenshot-signals"
rm -rf "$SIG"; mkdir -p "$SIG"
"$ROOT/Tools/vcam.sh" "$CARD" xapp
sleep 2

# Host side of the tour's handshakes: stop and start the camera to show a dropped link.
( while true; do
    for step in stop-camera start-camera; do
      if [ -f "$SIG/$step" ] && [ ! -f "$SIG/$step.done" ]; then
        if [ "$step" = stop-camera ]; then docker stop -t 1 darkslide-vcam >/dev/null; else docker start darkslide-vcam >/dev/null; fi
        touch "$SIG/$step.done"
      fi
    done
    sleep 0.3
  done ) &
WATCHER=$!
trap 'st=$?; kill $WATCHER 2>/dev/null; wait $WATCHER 2>/dev/null; docker start darkslide-vcam >/dev/null 2>&1; exit $st' EXIT

BUNDLE=$(grep '^PRODUCT_BUNDLE_IDENTIFIER' "$ROOT/Config/Signing.xcconfig" | sed 's/.*= *//')
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl privacy "$UDID" grant photos-add "$BUNDLE" 2>/dev/null || true
# A tidy status bar.
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 2>/dev/null || true
mkdir -p "$OUT"
TEST_RUNNER_DARKSLIDE_SCREENSHOTS="$OUT" TEST_RUNNER_DARKSLIDE_SIGNAL_DIR="$SIG" \
xcodebuild -project "$ROOT/Darkslide.xcodeproj" -scheme Darkslide -destination "id=$UDID" ${DERIVED_DATA:+-derivedDataPath "$DERIVED_DATA"} \
  -only-testing:DarkslideUITests/ScreenshotTour test CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "Test Case|error:|XCTAssert|TEST (SUCCEEDED|FAILED)"
echo "Screenshots: $OUT"
