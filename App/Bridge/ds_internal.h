// Shared by ds_bridge.c and ds_download.c. Not part of the Swift-facing API (ds_bridge.h).

#ifndef DS_INTERNAL_H
#define DS_INTERNAL_H

#include <stdint.h>
#include <libpict.h>
#include "ds_bridge.h"

/// What the download loop remembers about one connection.
struct ds_download_state {
    /// The last value written to 0xD226 (compress for phones) on this connection; -1 unknown.
    int d226;
    /// The camera's 0xD235 answer, as a request size: -1 not asked yet, 0 nothing usable.
    int64_t window;
};

int ds_download_run(struct PtpRuntime *r, struct ds_download_state *state, uint32_t handle, const ds_download_opts *opts,
                    ds_chunk_fn fn, ds_progress_fn progress, void *ctx, ds_download_stats *stats);

/// End of a batch: 0xD226 back to 0, as X App leaves it (and as setup sets it).
int ds_download_end(struct PtpRuntime *r, struct ds_download_state *state);

#endif
