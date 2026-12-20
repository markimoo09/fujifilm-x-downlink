// Downlink: the download loop the app uses. A variant of libfuji's fuji_download_file_ex
// (Vendor/libfuji/fuji.c), which stays as it was. Same camera conversation by default
// (properties, GetObjectInfo, GetPartialObject 1 MiB at a time), plus:
//  - the request size and strategy are chosen at run time (DS_DL_* in ds_bridge.h), including
//    the camera's own 0xD235 window that X App reads before its whole-file read;
//  - 0xD226 written once per batch instead of before and after every file, as X App does;
//  - timing for the log, with time to first byte for every request, and progress as bytes
//    arrive, so a big request doesn't sit at 0% and a stop doesn't wait for it to finish;
//  - resuming at a byte offset.
// libpict's 64 MB cap on one transaction (PTP_MAX_RECEIVE_SIZE) holds for every strategy.
//
// Runs on the camera queue, like every ds_* call (see ds_bridge.h).

#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <libpict.h>
#include "fuji.h"
#include "fujiptp.h"
#include "ds_internal.h"

/// Progress is reported at least this far apart (plus once per finished request).
#define DL_PROGRESS_STEP (256u * 1024u)
/// Buffers grown past this for a big request are given back afterwards.
#define DL_KEEP_BUFFER (4u << 20)
/// A stop with more than this still to come in the current request cuts the connection
/// instead of waiting (1 MiB requests, the default, always finish).
#define DL_CUT_AFTER (1u << 20)

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static unsigned long ms(uint64_t us) { return (unsigned long)(us / 1000u); }

struct dl {
    struct PtpRuntime *r;
    uint32_t handle;
    uint32_t size;      // the file's size
    uint32_t read;      // bytes of it delivered (or resumed past)
    ds_chunk_fn fn;
    ds_progress_fn progress;
    void *ctx;
    ds_download_stats *st;
    uint64_t data_start;
    /// The connection can't be trusted any more: skip the clean-up conversation.
    int fatal;
    /// A stop cut the current request short (see dl_read_hook).
    int cut;
    // The request being answered.
    uint32_t want;
    uint64_t sent;
    uint64_t ttfb;
    int waiting_for_first_byte;
    uint32_t on_wire;
    uint32_t reported;
};

// libpict calls this for every read off the command socket (r->report_read_progress).
static void dl_read_hook(struct PtpRuntime *r, unsigned int size) {
    struct dl *d = r->userdata;
    if (d == NULL) return;
    if (d->waiting_for_first_byte) {
        d->ttfb = now_us() - d->sent;
        d->waiting_for_first_byte = 0;
    }
    d->on_wire += size;
    // Asked to stop with a lot of this request still to come: reading the rest could take many
    // seconds, so stop reading now. libpict then fails at once (no retries); the connection is
    // out of step after that and the app reconnects.
    if (!d->cut && d->want > d->on_wire && d->want - d->on_wire > DL_CUT_AFTER && app_check_thread_cancel(r)) {
        d->cut = 1;
        r->io_kill_switch = 1;
        r->wait_for_response = 0;
        return;
    }
    if (d->progress == NULL) return;
    // What has arrived of the file, near enough: less the data container's header, and never
    // past what this request can bring (the response container follows the data).
    uint32_t data = d->on_wire > 12 ? d->on_wire - 12 : 0;
    if (data > d->want) data = d->want;
    uint64_t done = (uint64_t)d->read + data;
    if (done > d->size) done = d->size;
    if (done >= (uint64_t)d->reported + DL_PROGRESS_STEP) {
        d->reported = (uint32_t)done;
        d->progress(d->ctx, d->reported, d->size);
    }
}

static void dl_begin_request(struct dl *d, uint32_t want) {
    d->want = want;
    d->on_wire = 0;
    d->ttfb = 0;
    d->waiting_for_first_byte = 1;
    d->sent = now_us();
}

/// Room for a request's answer up front, so libpict's reader doesn't grow the buffer 100 KB at
/// a time (it wants a whole packet's worth of space past what it has read).
static void dl_reserve(struct PtpRuntime *r, uint32_t window) {
    size_t want = (size_t)window + 0x10000 + r->max_packet_size;
    if (want > r->data_length) ptp_buffer_resize(r, want); // on failure libpict grows it as it goes
}

static void dl_shrink(struct PtpRuntime *r) {
    if (r->data_length <= DL_KEEP_BUFFER) return;
    uint8_t *smaller = realloc(r->data, PTP_DEFAULT_SIZE);
    if (smaller == NULL) return;
    r->data = smaller;
    r->data_length = PTP_DEFAULT_SIZE;
    r->data_filled_length = 0;
}

/// Hands one answer's data to the app.
static int dl_deliver(struct dl *d, const uint8_t *data, uint32_t got) {
    uint64_t now = now_us();
    ds_download_stats *st = d->st;
    if (st->requests == 0) {
        d->data_start = d->sent;
        st->first_ttfb_us = d->ttfb;
        st->first_us = now - d->sent;
        st->first_bytes = got;
    } else {
        st->ttfb_rest_us += d->ttfb;
    }
    st->requests++;
    st->data_us = now - d->data_start;
    ptp_verbose_log(d->r, "Window %u at %u: %u bytes, first byte after %lu ms, all in %lu ms\n",
                    st->requests, d->read, got, ms(d->ttfb), ms(now - d->sent));
    if (d->fn(d->ctx, data, got, d->read, d->size)) return PTP_CANCELLED; // the app stopped it
    d->read += got;
    st->received += got;
    if (d->progress != NULL) {
        d->reported = d->read;
        d->progress(d->ctx, d->read, d->size);
    }
    return 0;
}

/// The data in the last answer libpict read, or 0 if it carried none.
static uint32_t dl_payload_length(struct PtpRuntime *r) {
    uint16_t type = 0;
    if (r->data_filled_length < 12) return 0;
    ptp_read_u16(r->data + 4, &type);
    // An answer without a data phase has only response parameters here, not file bytes.
    if (type != PTP_PACKET_TYPE_DATA) return 0;
    return ptp_get_payload_length(r);
}

/// A failed request: a stop that cut it short is a stop; anything else ends the connection.
static int dl_failed(struct dl *d, int rc) {
    d->fatal = 1;
    if (d->cut) {
        ptp_error_log(d->r, "Stopped in the middle of a request; dropping the connection");
        return PTP_CANCELLED;
    }
    ptp_verbose_log(d->r, "Download fail %d", rc);
    return rc;
}

// GetPartialObject in `window`-sized pieces: libfuji's loop with the size as a parameter.
static int dl_partial(struct dl *d, uint32_t window) {
    struct PtpRuntime *r = d->r;
    d->st->window = window;
    uint32_t left = d->size - d->read;
    dl_reserve(r, left < window ? left : window);
    while (d->read < d->size) {
        if (app_check_thread_cancel(r)) return PTP_CANCELLED;
        uint32_t want = d->size - d->read;
        if (want > window) want = window;
        dl_begin_request(d, want);
        int rc = ptp_get_partial_object(r, d->handle, d->read, want);
        if (rc == PTP_CHECK_CODE) return rc;
        if (rc) return dl_failed(d, rc);
        uint32_t got = dl_payload_length(r);
        if (got == 0) return PTP_RUNTIME_ERR;
        if (got > want) got = want; // never past what was asked for
        // A short answer: keep the next request on a 512-byte boundary (unaligned reads were
        // ~40x slower on an X100VI over USB). The rest of this answer is asked for again.
        if (got < want && d->read + got < d->size && got >= 512) got &= ~511u;
        rc = dl_deliver(d, ptp_get_payload(r), got);
        if (rc) return rc;
    }
    return 0;
}

// Standard GetObject: the whole file in one transaction.
static int dl_get_object(struct dl *d) {
    struct PtpRuntime *r = d->r;
    if (d->read > 0 || (uint64_t)d->size + 0x20000 > PTP_MAX_RECEIVE_SIZE) {
        // GetObject can't start midway, and one transaction can't carry this much.
        d->st->strategy = DS_DL_WHOLE;
        return dl_partial(d, DS_DL_MAX_CHUNK);
    }
    d->st->window = d->size;
    dl_reserve(r, d->size);
    if (app_check_thread_cancel(r)) return PTP_CANCELLED;
    dl_begin_request(d, d->size);
    int rc = ptp_get_object(r, (int)d->handle);
    if (rc == PTP_CHECK_CODE) {
        ptp_error_log(r, "The camera refused GetObject (0x%04X)", ptp_get_return_code(r));
        return rc;
    }
    if (rc) return dl_failed(d, rc);
    uint32_t got = dl_payload_length(r);
    if (got != d->size) ptp_error_log(r, "GetObject brought %u bytes of %u", got, d->size);
    if (got == 0) return PTP_RUNTIME_ERR;
    if (got > d->size) got = d->size;
    rc = dl_deliver(d, ptp_get_payload(r), got);
    if (rc) return rc;
    return d->read < d->size ? PTP_RUNTIME_ERR : 0;
}

/// The camera's 0xD235, read once per connection, as a request size. 0 when it gives nothing
/// usable: no answer, not 4 bytes, or outside 1 MiB to the transaction cap less 128 KiB.
static int dl_camera_window(struct PtpRuntime *r, struct ds_download_state *state, uint32_t *window) {
    if (state->window < 0) {
        state->window = 0;
        int rc = ptp_get_prop_value(r, PTP_DPC_FUJI_CompressionCutOff_D235);
        uint32_t len = rc == 0 ? dl_payload_length(r) : 0;
        uint32_t value = 0;
        if (len == 4) ptp_read_u32(ptp_get_payload(r), &value);
        if (len == 4 && value >= 0x100000 && value <= PTP_MAX_RECEIVE_SIZE - 0x20000) {
            state->window = value & ~511u;
            app_print(r, "Camera's 0xD235 window: %u bytes (0x%X)", value, value);
        } else {
            app_print(r, "Camera's 0xD235 gave no window (rc %d, %u bytes, value 0x%X)", rc, len, value);
        }
        if (rc && rc != PTP_CHECK_CODE) return rc;
    }
    *window = (uint32_t)state->window;
    return 0;
}

static void dl_set_d226(struct PtpRuntime *r, struct ds_download_state *state, int value, int always) {
    if (!always && state->d226 == value) return;
    // libfuji ignores the answer; only a write that went through is remembered.
    int rc = ptp_set_prop_value16(r, PTP_DPC_FUJI_CompressSmall_D226, (uint16_t)value);
    state->d226 = rc == 0 ? value : -1;
}

// ---- The download ------------------------------------------------------------------

int ds_download_run(struct PtpRuntime *r, struct ds_download_state *state, uint32_t handle, const ds_download_opts *opts_in,
                    ds_chunk_fn fn, ds_progress_fn progress, void *ctx, ds_download_stats *stats) {
    ds_download_opts opts = { .strategy = DS_DL_PARTIAL, .chunk_size = DS_DL_DEFAULT_CHUNK, .compress_per_file = 1 };
    if (opts_in != NULL) opts = *opts_in;
    ds_download_stats local;
    ds_download_stats *st = stats != NULL ? stats : &local;
    memset(st, 0, sizeof(*st));

    uint32_t chunk = opts.chunk_size ? opts.chunk_size : DS_DL_DEFAULT_CHUNK;
    if (chunk < 4096) chunk = 4096;
    if (chunk > DS_DL_MAX_CHUNK) chunk = DS_DL_MAX_CHUNK;
    chunk &= ~511u;
    int strategy = opts.strategy;
    if (strategy < DS_DL_PARTIAL || strategy > DS_DL_CAMERA_WINDOW) strategy = DS_DL_PARTIAL;
    st->strategy = strategy;
    int per_file = opts.compress_per_file != 0;

    fujipriv_t *fuji = fuji_get(r);
    int xapp = fuji->transport == FUJI_FEATURE_XAPP_WIRELESS_COMM;
    int rc = 0;
    uint64_t t0 = now_us();

    ptp_verbose_log(r, "Downloading object %d\n", handle);

    if (fuji->transport == FUJI_FEATURE_WIRELESS_COMM) {
        rc = fuji_get_events(r);
        if (rc) return rc;

        // Seems to take a while in some cases.
        r->wait_for_response = 3;
        rc = ptp_set_prop_value16(r, PTP_DPC_FUJI_EnableCorrectFileSize_D227, 1);
    } else if (xapp) {
        dl_set_d226(r, state, fuji->compress_images_for_smartphone ? 1 : 2, per_file);
    }

    ptp_mutex_lock(r);

    struct dl d = { .r = r, .handle = handle, .fn = fn, .progress = progress, .ctx = ctx, .st = st };
    uint64_t t1 = now_us();
    st->setup_us = t1 - t0;
    struct PtpObjectInfo oi;
    memset(&oi, 0, sizeof(oi));
    rc = ptp_get_object_info(r, handle, &oi);
    st->info_us = now_us() - t1;
    if (rc) goto end;
    plat_update_object_info(r, (int)handle, &oi);
    st->size = d.size = oi.compressed_size;

    // Compression properties probably only apply for JPEGs
    if (oi.obj_format != PTP_OF_JPEG) {
        if (fuji->transport == FUJI_FEATURE_WIRELESS_COMM) {
            rc = ptp_set_prop_value16(r, PTP_DPC_FUJI_EnableCorrectFileSize_D227, 0);
        } else if (xapp) {
            dl_set_d226(r, state, 2, per_file);
        }
    }

    // Carry on from where an earlier attempt stopped, if it's still the same file.
    uint32_t resume_at = opts.start_offset & ~511u;
    if (resume_at > 0 && opts.expected_size == d.size && resume_at < d.size) {
        d.read = resume_at;
        ptp_verbose_log(r, "Resuming at byte %u of %u\n", d.read, d.size);
    }
    st->start_offset = d.read;

    r->userdata = &d;
    r->report_read_progress = dl_read_hook;
    switch (strategy) {
        case DS_DL_WHOLE: rc = dl_partial(&d, DS_DL_MAX_CHUNK); break;
        case DS_DL_GET_OBJECT: rc = dl_get_object(&d); break;
        case DS_DL_CAMERA_WINDOW: {
            uint32_t window = 0;
            rc = dl_camera_window(r, state, &window);
            st->camera_window = window;
            if (rc) d.fatal = 1;
            else rc = dl_partial(&d, window ? window : chunk);
            break;
        }
        default: rc = dl_partial(&d, chunk); break;
    }
    r->report_read_progress = NULL;
    r->userdata = NULL;
    if (rc == 0) ptp_verbose_log(r, "Took %ld seconds\n", (long)((now_us() - t0) / 1000000u));

    end:;
    if (d.fatal) {
        // As libfuji: a broken connection gets no clean-up conversation.
        ptp_mutex_unlock(r);
        dl_shrink(r);
        st->total_us = now_us() - t0;
        return rc;
    }
    if (fuji->transport == FUJI_FEATURE_WIRELESS_COMM) {
        int crc = fuji_get_events(r);
        if (crc) {
            ptp_mutex_unlock(r);
            st->total_us = now_us() - t0;
            return crc;
        }
        crc = ptp_set_prop_value16(r, PTP_DPC_FUJI_EnableCorrectFileSize_D227, 0);
        // Downlink: libfuji returns this instead of the download's own result, so a failed or
        // cancelled download looked like a success on these cameras.
        if (rc == 0) rc = crc;
    } else if (xapp && per_file) {
        dl_set_d226(r, state, 2, 1);
    }
    ptp_mutex_unlock(r);
    dl_shrink(r);
    st->total_us = now_us() - t0;
    return rc;
}

int ds_download_end(struct PtpRuntime *r, struct ds_download_state *state) {
    if (fuji_get(r)->transport != FUJI_FEATURE_XAPP_WIRELESS_COMM || state->d226 == 0) return 0;
    int rc = ptp_set_prop_value16(r, PTP_DPC_FUJI_CompressSmall_D226, 0);
    state->d226 = rc == 0 ? 0 : -1;
    return rc;
}
