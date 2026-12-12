#!/bin/sh
# Screenshot tour of every screen against the vcam camera simulator.
# Usage: Tools/screenshots.sh <photo-folder> <simulator-udid> [out-dir]
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARD="$1"; UDID="$2"; OUT="${3:-$ROOT/docs/screenshots}"
"$ROOT/Tools/vcam.sh" "$CARD" xapp
sleep 2
BUNDLE=$(grep PRODUCT_BUNDLE_IDENTIFIER "$ROOT/Config/Signing.xcconfig" | sed 's/.*= *//')
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl privacy "$UDID" grant photos-add "$BUNDLE" 2>/dev/null || true
# A tidy status bar.
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 2>/dev/null || true
mkdir -p "$OUT"
TEST_RUNNER_DARKSLIDE_SCREENSHOTS="$OUT" \
xcodebuild -project "$ROOT/Darkslide.xcodeproj" -scheme Darkslide -destination "id=$UDID" \
  -only-testing:DarkslideUITests/ScreenshotTour test CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "Test Case|error:|XCTAssert|TEST (SUCCEEDED|FAILED)"
echo "Screenshots: $OUT"
