# Vendored code

| Library | Source | Commit | License |
|---|---|---|---|
| libfuji | https://github.com/petabyt/libfuji | 59034fb7aa26a7a62f9c20e2f5f9442454753c1f | MIT |
| libpict (camlib) | https://github.com/petabyt/camlib | 753a1c6f5b49fb7c006215b26c8c915da965c782 | Apache-2.0 |

`libfuji/data.c` is renamed to `fuji_data.c` so it does not clash with libpict's `data.c`.

Only the files needed for Wi-Fi (PTP/IP) connections are copied. USB, raw conversion (fp),
and the libpak module glue are left out. App-specific glue lives in App/Bridge.

## Local patches (network input hardening)

The camera is reached over Wi-Fi that anyone can impersonate, so lengths and counts read off
the wire are bounds-checked before use. Patched spots are marked `// Downlink:` in the source.

- `libpict/libpict.h`: `PTP_MAX_RECEIVE_SIZE` (64 MB) cap for a single transaction.
- `libpict/transport.c`: `ptpusb_read_all_packets` rejects container lengths < 12 or above the cap
  (data and response containers) and stops once a transaction exceeds the cap;
  `ptpip_read_packet` rejects PTP/IP packet lengths < 8 or above the cap.
- `libpict/packet.c`: `ptp_get_payload_length` clamps to the bytes actually received (USB-style)
  or to the DATA_END packet size (PTP/IP), so it can't underflow or overrun.
- `libpict/lib.c`: `ptp_buffer_resize` keeps the old buffer if `realloc` fails;
  `ptp_send_data` no longer unlocks the mutex after a successful resize.
- `libpict/operations.c`: `dup_uint_array` (object handles, storage IDs) bounds the count by the
  payload size; `ptpip_init_command_request` bounds the reply length.
- `libpict/data.c`: `ptp_read_string` always NUL-terminates and returns the on-wire size;
  `ptp_parse_device_info` bounds arrays by the payload, not the whole buffer.
- `libfuji/fuji.c`: init handshake validates 8 <= length <= 4 KB, reads the full reply and
  zero-pads it before parsing; live view frames require 18 <= length <= 16 MB, check the resize,
  report only bytes read and set `*size = 0` on error; the D621 object handle list bounds the count by
  the payload and unlocks the mutex on every error path; `fuji_get_events` clamps the event count
  to the payload and indexes the tether handle list correctly; the property descriptor list is
  only parsed when `ptp_send` succeeded; AutoSave EXIF reads clamp copies to their buffers.
- `libfuji/fuji_data.c`: `fuji_register_device_info` checks every read against the payload and
  entry length and returns an error instead of aborting on malformed data.

## Local patches (behaviour)

- `libfuji/fuji.c`: `fuji_setup`'s wait for "Press OK to allow access" checks
  `app_check_thread_cancel` on every turn and returns `PTP_CANCELLED`. Upstream it loops until
  OK is pressed, so an attempt the app gave up on kept holding the camera's only connection.

## Local additions

- The app downloads files with its own variant of libfuji's `fuji_download_file_ex`, in
  `App/Bridge/ds_download.c` (`fuji_download_file_ex` itself is unchanged and unused). By default
  it has the same conversation (GetObjectInfo, then GetPartialObject 1 MiB at a time). On top:
  - the request size and method are chosen at run time: GetPartialObject in any size up to
    60 MiB, the whole file in one GetPartialObject, standard GetObject, or the size the camera's
    0xD235 suggests (read once per connection, used only if it is a 4-byte value from 1 MiB to
    libpict's `PTP_MAX_RECEIVE_SIZE` less 128 KiB). libpict's 64 MB cap on one transaction holds
    for all of them;
  - in a batch, 0xD226 (resize for phones) is written only when it changes and set back to 0 at
    the end (`ds_end_downloads`), instead of before and after every file;
  - libpict's `report_read_progress` hook gives progress inside a request and the time to first
    byte of every request (logged per request). A stop with more than 1 MiB of a request still to
    come stops reading at once; the connection is then out of step and the app reconnects;
  - after a short answer the next request starts on a 512-byte boundary;
  - resuming at a byte offset (rounded down to 512) if the file's size hasn't changed.
  One fix is marked `// Downlink:` there: on the camera-Wi-Fi-menu transport libfuji returned the
  result of its clean-up instead of the download's, so a failed download looked like a success.
- `ds_get_object_prop` in `App/Bridge/ds_bridge.c` sends MTP GetObjectPropValue (0x9803) for the
  speed test's one-off ObjectSize probe, with libpict's response retries turned off for that call.
