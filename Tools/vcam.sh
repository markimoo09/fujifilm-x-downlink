#!/bin/sh
# Runs the vcam Fujifilm camera simulator (https://github.com/petabyt/vcam) in Docker.
# Usage: Tools/vcam.sh <photo-folder> [xapp|legacy]
#   xapp   = newer camera reached after Bluetooth handover (X-M5/X-T5 style)  [default]
#   legacy = camera Wi-Fi menu (live view works in this mode)
# Build the image first: git clone https://github.com/petabyt/vcam && docker build -t vcam-fuji vcam
#
# Several can run side by side (one per test agent):
#   VCAM_NAME   container name                          [downlink-vcam]
#   VCAM_PORT   host port for the camera's command port [55740]; the event and live view
#               ports go on the next two. In the app: Camera address → 127.0.0.1:<port>
#   VCAM_RATE   cap the camera's uplink to about real camera Wi-Fi speed, e.g. 48mbit, so a
#               transfer takes long enough to stop or cut off midway (needs vcam-fuji-xm5)
#   VCAM_IMAGE  docker image                            [vcam-fuji-xm5 if built, else vcam-fuji]
# The vcam-fuji-xm5 image (see docs/testing.md) reports an X-M5 and dates files by their mtime.
set -e
CARD="$(cd "$1" && pwd)"
MODE="${2:-xapp}"
NAME="${VCAM_NAME:-downlink-vcam}"
PORT="${VCAM_PORT:-55740}"
if [ -z "$VCAM_IMAGE" ]; then
  # Asked twice: under load one inspect can time out, and silently falling back gave an X-T5.
  if docker image inspect vcam-fuji-xm5 >/dev/null 2>&1 || { sleep 2; docker image inspect vcam-fuji-xm5 >/dev/null 2>&1; }; then
    VCAM_IMAGE=vcam-fuji-xm5
  else
    VCAM_IMAGE=vcam-fuji; echo "vcam-fuji-xm5 not found; using vcam-fuji (an X-T5)" >&2
  fi
fi
docker rm -f "$NAME" >/dev/null 2>&1 || true
if [ "$MODE" = "legacy" ]; then ARGS="fuji_x_t4 tcp"; else ARGS="fuji_x_t5 tcp --ble-handover"; fi
RUN="./build/vcam $ARGS --ip 0.0.0.0 --fs /card"
CAPS=""
if [ -n "$VCAM_RATE" ]; then
  # Re-applied on every container start (docker restart / stop+start keep the limit).
  RUN="tc qdisc add dev eth0 root tbf rate $VCAM_RATE burst 512kb latency 500ms; $RUN"
  CAPS="--cap-add NET_ADMIN"
fi
docker run -d --name "$NAME" $CAPS -p "$PORT:55740" -p "$((PORT + 1)):55741" -p "$((PORT + 2)):55742" \
  -v "$CARD:/card:ro" "$VCAM_IMAGE" sh -c "$RUN" >/dev/null
if [ "$PORT" = 55740 ]; then ADDR=127.0.0.1; else ADDR="127.0.0.1:$PORT"; fi
echo "vcam $NAME running ($MODE, $VCAM_IMAGE${VCAM_RATE:+, $VCAM_RATE}). In the app: Settings → Camera address → $ADDR"
