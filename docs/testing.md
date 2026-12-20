# Testing

## Unit tests

```sh
xcodebuild -project Downlink.xcodeproj -scheme Downlink -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:DownlinkTests test CODE_SIGNING_ALLOWED=NO
```

## Against a simulated camera (vcam)

[vcam](https://github.com/petabyt/vcam) simulates a Fujifilm camera in Docker. Build `vcam-fuji` from a vcam checkout
(`docker build -t vcam-fuji <vcam>`), then `docker build -t vcam-fuji-xm5 Tools/vcam-xm5`. The X-M5 image reports
an X-M5, dates each file by its modification time (so a card can span several days), and has `tc` to hold the link
to real camera Wi-Fi speed.

A card big enough to stop or cut off a transfer midway (APFS clones, so it costs no disk):

```sh
python3 -I Tools/make-card.py <folder-with-a-few-X-M5-jpgs> /tmp/card120 120 3 [ratings.json]
```

Then the UI tests, on their own camera and simulator so several can run side by side:

```sh
DERIVED_DATA=/tmp/dd-a VCAM_NAME=vcam-a VCAM_PORT=57740 VCAM_RATE=48mbit \
  Tools/run-uitests.sh /tmp/card120 <simulator-udid> [DownlinkUITests/SomeTests/testSomething ...]
```

The app reaches that camera at `127.0.0.1:57740` (Settings → Camera address; the UI tests pass it in). A test can
ask the host to `restart-camera`, `stop-camera`, `start-camera`, `slow-link` or `fast-link`, or `app-log` (copies the
app's log to `app-log.txt` in the signal folder; see `handshake` in `UITests/TransferFlowUITests.swift`), or run any
`HOST_HOOKS/host-*` script, e.g. to change the card.

The simulator never runs out of background time under XCUITest. Launch with `-downlink.backgroundSeconds 24` (debug
builds) to give the app a shorter budget, so the pause and goodbye before suspension happen in a test.
