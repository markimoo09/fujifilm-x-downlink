#!/bin/sh
# End-to-end UI tests against the vcam camera simulator, including a camera restart
# mid-session to check that the app reconnects on its own.
# Usage: Tools/run-uitests.sh <photo-folder> <simulator-udid> [only-testing...]
#   e.g. Tools/run-uitests.sh /tmp/card <udid> DownlinkUITests/TransferFlowUITests/testStopAndResume
# Environment:
#   DERIVED_DATA=<dir>   build somewhere other than the default DerivedData
#   VCAM_NAME, VCAM_PORT, VCAM_RATE, VCAM_IMAGE   passed to Tools/vcam.sh (run several side by side)
#   HOST_HOOKS=<dir>     extra handshakes: a test signalling "host-foo" runs <dir>/host-foo
#                        (with the container name as $1), e.g. to change the card
#   KEEP_VCAM=1          leave the camera running afterwards
#   KEEP_SIM=1           leave the simulator booted afterwards (it's shut down by default:
#                        idle simulators keep the Mac busy)
# Builds run at low priority on 4 cores without parallel test clones, so the Mac stays usable, and
# a failure doesn't start a sysdiagnose (which held runs up for ten minutes).
# Handshakes a test can ask for: restart-camera, stop-camera, start-camera, slow-link, fast-link,
# and app-log (copies the app's log to app-log.txt in the signal folder).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARD="$1"; UDID="$2"; shift 2
NAME="${VCAM_NAME:-downlink-vcam}"
PORT="${VCAM_PORT:-55740}"
if [ "$PORT" = 55740 ]; then ADDRESS=127.0.0.1; else ADDRESS="127.0.0.1:$PORT"; fi
SIG="${TMPDIR:-/tmp}/downlink-uitest-signals-$NAME"
rm -rf "$SIG"; mkdir -p "$SIG"
BUNDLE=$(grep '^PRODUCT_BUNDLE_IDENTIFIER' "$ROOT/Config/Signing.xcconfig" | sed 's/.*= *//')
VCAM_NAME="$NAME" VCAM_PORT="$PORT" "$ROOT/Tools/vcam.sh" "$CARD" xapp
sleep 2

# Host side of the tests' handshakes.
( while true; do
    for f in "$SIG"/*; do
      [ -e "$f" ] || continue
      step=$(basename "$f")
      case "$step" in *.done|*.png|*.jpg|*.txt|*.log|*.json) continue ;; esac
      [ -e "$SIG/$step.done" ] && continue
      case "$step" in
        restart-camera) echo "[host] restarting camera"; docker restart -t 1 "$NAME" >/dev/null; sleep 2 ;;
        stop-camera) echo "[host] camera off"; docker stop -t 1 "$NAME" >/dev/null ;;
        start-camera) echo "[host] camera on"; docker start "$NAME" >/dev/null; sleep 1 ;;
        fast-link) echo "[host] link cap lifted"; docker exec "$NAME" tc qdisc del dev eth0 root 2>/dev/null || true ;;
        app-log) c=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data 2>/dev/null) && cp "$c/Documents/downlink-log.txt" "$SIG/app-log.txt" 2>/dev/null; echo "[host] app log copied" ;;
        slow-link) echo "[host] link capped"; docker exec "$NAME" tc qdisc replace dev eth0 root tbf rate "${VCAM_RATE:-48mbit}" burst 512kb latency 500ms 2>/dev/null || true ;;
        host-*) if [ -n "$HOST_HOOKS" ] && [ -x "$HOST_HOOKS/$step" ]; then echo "[host] $step"; "$HOST_HOOKS/$step" "$NAME" || true; else echo "[host] no hook for $step"; fi ;;
        *) echo "[host] unknown handshake $step" ;;
      esac
      # Ready for the same step again: the test deletes the old .done before asking.
      rm -f "$SIG/$step"; touch "$SIG/$step.done"
    done
    sleep 0.3
  done ) &
WATCHER=$!
cleanup() {
  kill $WATCHER 2>/dev/null || true
  wait $WATCHER 2>/dev/null || true
  [ -n "$KEEP_VCAM" ] || docker rm -f "$NAME" >/dev/null 2>&1 || true
  [ -n "$KEEP_SIM" ] || xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl privacy "$UDID" grant photos-add "$BUNDLE" 2>/dev/null || true

ONLY="-only-testing:DownlinkUITests"
if [ $# -gt 0 ]; then ONLY=""; for t in "$@"; do ONLY="$ONLY -only-testing:$t"; done; fi

TEST_RUNNER_DOWNLINK_VCAM=1 TEST_RUNNER_DOWNLINK_SIGNAL_DIR="$SIG" TEST_RUNNER_DOWNLINK_CAMERA_ADDRESS="$ADDRESS" \
nice -n 15 xcodebuild -project "$ROOT/Downlink.xcodeproj" -scheme Downlink -destination "id=$UDID" ${DERIVED_DATA:+-derivedDataPath "$DERIVED_DATA"} \
  -jobs 4 -parallel-testing-enabled NO -collect-test-diagnostics never $ONLY test CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "Test Case|error|XCTAssert|\[host\]|TEST (SUCCEEDED|FAILED)"
echo "Signals and screenshots: $SIG"
