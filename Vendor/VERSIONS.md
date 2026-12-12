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
the wire are bounds-checked before use. Patched spots are marked `// Darkslide:` in the source.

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
