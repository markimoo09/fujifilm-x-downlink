# Vendored code

| Library | Source | Commit | License |
|---|---|---|---|
| libfuji | https://github.com/petabyt/libfuji | 59034fb7aa26a7a62f9c20e2f5f9442454753c1f | MIT |
| libpict (camlib) | https://github.com/petabyt/camlib | 753a1c6f5b49fb7c006215b26c8c915da965c782 | Apache-2.0 |

`libfuji/data.c` is renamed to `fuji_data.c` so it does not clash with libpict's `data.c`.

Only the files needed for Wi-Fi (PTP/IP) connections are copied. USB, raw conversion (fp),
and the libpak module glue are left out. Files are unmodified; app-specific glue lives in
App/Bridge.
