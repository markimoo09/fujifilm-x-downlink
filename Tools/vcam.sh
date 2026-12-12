#!/bin/sh
# Runs the vcam Fujifilm camera simulator (https://github.com/petabyt/vcam) in Docker.
# Usage: Tools/vcam.sh <photo-folder> [xapp|legacy]
#   xapp   = newer camera reached after Bluetooth handover (X-M5/X-T5 style)  [default]
#   legacy = camera Wi-Fi menu (live view works in this mode)
# Build the image first: git clone https://github.com/petabyt/vcam && docker build -t vcam-fuji vcam
set -e
CARD="$(cd "$1" && pwd)"
MODE="${2:-xapp}"
docker rm -f darkslide-vcam >/dev/null 2>&1 || true
if [ "$MODE" = "legacy" ]; then ARGS="fuji_x_t4 tcp"; else ARGS="fuji_x_t5 tcp --ble-handover"; fi
docker run -d --name darkslide-vcam -p 55740:55740 -p 55741:55741 -p 55742:55742 -v "$CARD:/card:ro" vcam-fuji \
  sh -c "./build/vcam $ARGS --ip 0.0.0.0 --fs /card" >/dev/null
echo "vcam running ($MODE). In the app: Settings → Camera address → 127.0.0.1"
