# Darkslide

An iPhone app that transfers photos from a Fujifilm camera without the official app's dropped connections.
You filter by star rating, file type and date, then tap once. If the link drops, it reconnects on its own and
picks up where it left off. It also has remote shooting with live view.

It's built on [libfuji](https://github.com/petabyt/libfuji) and libpict by Daniel Cook. These are the camera
libraries behind the Android app [Fudge](https://github.com/petabyt/fudge). The C code is compiled straight into
the app; the iPhone parts are written in Swift.

## Install on your iPhone (free, no paid developer account)

1. Open `Darkslide.xcodeproj` in Xcode.
2. Click the **Darkslide** target, open **Signing & Capabilities**, and set **Team** to your Apple ID's
   *Personal Team*. If you haven't signed in yet, use Xcode → Settings → Accounts.
3. If Xcode says the bundle ID is taken, change `PRODUCT_BUNDLE_IDENTIFIER` in `Config/Signing.xcconfig`.
4. Plug in your iPhone, choose it as the run destination, and press **Run** (⌘R).
5. The first time, the iPhone asks you to:
   - turn on **Settings → Privacy & Security → Developer Mode** and restart;
   - trust your developer profile under **Settings → General → VPN & Device Management**.

With free signing, the app stops opening after **7 days**. Plug the iPhone in and press Run again to renew it.
Your transfer history and settings are kept.

## First connection (X-M5 and other recent cameras)

1. Open the app and tap **Pair**.
2. On the camera, go to **Network/USB Setting → Bluetooth/Smartphone Setting → Pairing Registration**.
3. Accept the Bluetooth pairing prompt on the iPhone.
4. The app wakes the camera's Wi-Fi and shows its network name and password. Join that network once in
   **Settings → Wi-Fi**, then come back to the app. The iPhone remembers the network after that.
5. Press OK on the camera if it asks to allow the connection.

After the first time, opening the app is enough. It wakes the camera over Bluetooth, waits for the iPhone to
join the camera's Wi-Fi, and connects.

For older cameras, go to Settings → Connect using → **Camera Wi-Fi menu**. Then start *Wireless communication*
from the camera's playback menu.

## If something goes wrong

Settings → **Connection log** shows everything the camera library said. The share button there exports it.

## Project layout

| Path | What |
|---|---|
| `App/Sources/Camera` | Bluetooth pairing/wake (`BluetoothLink`), the connect-and-reconnect loop (`ConnectionManager`), and the Swift wrapper around the C library (`CameraSession`) |
| `App/Sources/Transfer` | Filters, star-rating reader, card scanning, transfer queue, duplicate tracking |
| `App/Sources/Views` | SwiftUI screens |
| `App/Bridge` | C glue between libfuji and Swift |
| `Vendor` | Unmodified libfuji + libpict sources (see `Vendor/VERSIONS.md`) |
| `Tools` | Mac smoke test and the vcam camera-simulator scripts |

## Development

- After adding or removing files, run `xcodegen` to regenerate the Xcode project.
- To run the unit tests: `xcodebuild -scheme Darkslide -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test`
- To test without a camera, use [vcam](https://github.com/petabyt/vcam), which simulates a Fujifilm camera.
  Build its Docker image (`docker build -t vcam-fuji <vcam checkout>`), then:
  - `Tools/vcam.sh <folder-with-DCIM> xapp` starts a simulated X-T5. In the app, set **Settings → Camera address** to `127.0.0.1`.
  - `Tools/smoketest.sh 127.0.0.1 xapp` tests the C bridge from the Mac.
  - `Tools/run-uitests.sh <folder> <simulator-udid>` runs the full UI flow, restarting the camera partway through.
