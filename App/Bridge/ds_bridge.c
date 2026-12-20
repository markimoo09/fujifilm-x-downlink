// Glue between the vendored libfuji/libpict C code and the Swift app.
//
// libfuji expects the "frontend" to implement a handful of hooks (app.h and the
// libpict log functions). They live here and forward to a single Swift log sink.

#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libpict.h>
#include "fuji.h"
#include "fujiptp.h"
#include "ds_bridge.h"
#include "ds_internal.h"

// Defined in fuji.c but not declared in fuji.h.
void fuji_ptp_close(struct PtpRuntime *r);
int fuji_capture(struct PtpRuntime *r);

struct ds_session {
    struct PtpRuntime *r;
    char camera_name[64];
    // libpict hit ptp_panic mid-call: its state (and its recursive mutex) can't be
    // trusted any more. Every later call fails as "connection lost" so the app reconnects.
    int poisoned;
    // Newer bodies only answer GetThumb and GetPartialObject for the picture whose
    // GetObjectInfo came last; otherwise they stay silent. -1 = unknown.
    int64_t info_handle;
    // What the download loop remembers about this connection (ds_download.c).
    struct ds_download_state dl;
};

// libpict calls ptp_panic (noreturn) when the camera sends something it can't parse.
// Upstream that aborts the process. Here every entry point records a recovery point,
// and ptp_panic jumps back to it instead: the session is dropped, the app survives.
static _Thread_local jmp_buf *tl_recover = NULL;

// After a panic: refuse further I/O, close the sockets, and release any hold this thread
// still has on the runtime's recursive mutex (the jump skipped libpict's unlocks).
static void drop_after_panic(struct PtpRuntime *r) {
    if (r == NULL) return;
    r->io_kill_switch = 1;
    // A download's progress hook points into the stack frame the jump just left.
    r->report_read_progress = NULL;
    r->userdata = NULL;
    ptpip_device_close(r);
    ptp_mutex_unlock_thread(r);
}

#define GUARD_BEGIN(s) \
    if ((s) != NULL && (s)->poisoned) return DS_ERR_IO; \
    jmp_buf jb__; jmp_buf *prev__ = tl_recover; \
    if (setjmp(jb__)) { \
        tl_recover = prev__; \
        if ((s) != NULL) { (s)->poisoned = 1; drop_after_panic((s)->r); } \
        return DS_ERR_IO; \
    } \
    tl_recover = &jb__;
#define GUARD_END() tl_recover = prev__;

static _Atomic(ds_log_fn) g_log = NULL;
static atomic_int g_cancel = 0;

struct ds_open_cancel { atomic_int requested; };
// The cancel of the open running on this thread, if it has one. An open answers to its own
// cancel only: a stop meant for the last session's download mustn't end it, and clearing that
// stop mustn't undo the cancel of an open the app has given up on.
static _Thread_local ds_open_cancel *tl_open_cancel = NULL;
// libfuji reports the camera name through a global hook, not per session.
// The app only ever has one live session, so the hook writes here.
static ds_session *_Atomic g_current = NULL;

void ds_install_callbacks(ds_log_fn log) {
    atomic_store(&g_log, log);
    // Writing to a socket the camera has reset raises SIGPIPE, which silently kills the
    // app (no crash report). Ignore it; the write then fails with EPIPE and we reconnect.
    signal(SIGPIPE, SIG_IGN);
}
void ds_set_cancel(int cancel) { atomic_store(&g_cancel, cancel); }
void ds_free(void *p) { free(p); }

static void emit(int level, const char *fmt, va_list args) {
    ds_log_fn log = atomic_load(&g_log);
    if (log == NULL) return;
    char buf[1024];
    vsnprintf(buf, sizeof(buf), fmt, args);
    // libfuji messages often end in '\n'; the Swift side adds its own line breaks.
    size_t n = strlen(buf);
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = '\0';
    if (n == 0) return;
    log(level, buf);
}

static void emitf(int level, const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    emit(level, fmt, args);
    va_end(args);
}

// ---- Hooks required by libpict ------------------------------------------------

void ptp_verbose_log(struct PtpRuntime *r, const char *fmt, ...) {
    (void)r;
    va_list args;
    va_start(args, fmt);
    emit(DS_LOG_VERBOSE, fmt, args);
    va_end(args);
}

void ptp_error_log(struct PtpRuntime *r, const char *fmt, ...) {
    (void)r;
    va_list args;
    va_start(args, fmt);
    emit(DS_LOG_ERROR, fmt, args);
    va_end(args);
}

__attribute__((noreturn)) void ptp_panic(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    emit(DS_LOG_ERROR, fmt, args);
    va_end(args);
    jmp_buf *recover = tl_recover;
    if (recover != NULL) {
        emitf(DS_LOG_ERROR, "The camera sent something unexpected; dropping the connection");
        longjmp(*recover, 1);
    }
    abort();
}

// ---- Hooks required by libfuji (app.h) ----------------------------------------

void plat_dbg(char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    emit(DS_LOG_VERBOSE, fmt, args);
    va_end(args);
}

void app_print(struct PtpRuntime *r, char *fmt, ...) {
    (void)r;
    va_list args;
    va_start(args, fmt);
    emit(DS_LOG_INFO, fmt, args);
    va_end(args);
}

void app_send_cam_name(struct PtpRuntime *r, const char *name) {
    (void)r;
    ds_session *s = atomic_load(&g_current);
    if (s != NULL && name != NULL) {
        strncpy(s->camera_name, name, sizeof(s->camera_name) - 1);
        s->camera_name[sizeof(s->camera_name) - 1] = '\0';
    }
    emitf(DS_LOG_VERBOSE, "Camera name: %s", name ? name : "(null)");
}

void app_update_storage_info(struct PtpRuntime *r) { (void)r; }
void app_report_download_speed(struct PtpRuntime *r, long time, size_t size) { (void)r; (void)time; (void)size; }
// An open made with its own cancel, and that cancel requested. (ds_open without one keeps
// libfuji's own checkpoints on the global flag and nothing more.)
static int open_cancelled(void) {
    ds_open_cancel *open = tl_open_cancel;
    return open != NULL && atomic_load(&open->requested);
}

static int cancel_requested(void) {
    ds_open_cancel *open = tl_open_cancel;
    if (open != NULL) return atomic_load(&open->requested);
    return atomic_load(&g_cancel);
}
int app_check_thread_cancel(struct PtpRuntime *r) { (void)r; return cancel_requested(); }
int plat_update_object_info(struct PtpRuntime *r, int handle, const struct PtpObjectInfo *oi) { (void)r; (void)handle; (void)oi; return 0; }
int app_ptp_download_file(struct PtpRuntime *r, struct PtpObjectInfo *oi, int object_id, unsigned int max_chunk_size, int index) {
    (void)r; (void)oi; (void)object_id; (void)max_chunk_size; (void)index;
    return 0;
}
// Only used by the camera's "send selected images" mode, which this app doesn't drive.
int app_queue_file_for_download(struct PtpRuntime *r, int object_id) { (void)r; (void)object_id; return 0; }
int fuji_discovery_check_cancel(struct PtpRuntime *r) { (void)r; return cancel_requested(); }

ds_open_cancel *ds_open_cancel_new(void) { return calloc(1, sizeof(ds_open_cancel)); }
void ds_open_cancel_request(ds_open_cancel *cancel) { if (cancel != NULL) atomic_store(&cancel->requested, 1); }
int ds_open_cancel_requested(ds_open_cancel *cancel) { return cancel != NULL && atomic_load(&cancel->requested); }
void ds_open_cancel_free(ds_open_cancel *cancel) { free(cancel); }

// ---- Session ------------------------------------------------------------------

static ds_session *open_impl(const char *ip, int port, int mode, const char *client_name, int *out_rc) {
    int rc;
    ds_session *s = calloc(1, sizeof(*s));
    if (s == NULL) { *out_rc = DS_ERR_RUNTIME; return NULL; }
    s->info_handle = -1;
    s->dl = (struct ds_download_state){ .d226 = -1, .window = -1 };
    atomic_store(&g_current, s);

    struct PtpRuntime *r = fuji_ptp_new(PTP_IP_USB);
    s->r = r;
    r->priv->transport = (mode == DS_MODE_XAPP) ? FUJI_FEATURE_XAPP_WIRELESS_COMM : FUJI_FEATURE_WIRELESS_COMM;
    strncpy(r->priv->ip_address, ip, sizeof(r->priv->ip_address) - 1);

    emitf(DS_LOG_INFO, "Connecting to camera at %s…", ip);
    rc = ptpip_connect(r, r->priv->ip_address, port, 1);
    if (rc == 0 && open_cancelled()) rc = PTP_CANCELLED;
    if (rc) {
        if (rc == PTP_CANCELLED) emitf(DS_LOG_VERBOSE, "Connecting cancelled");
        else emitf(DS_LOG_ERROR, "Couldn't reach the camera at %s:%d", ip, port);
        ptpip_device_close(r);
        fuji_ptp_close(r);
        free(s);
        atomic_store(&g_current, NULL);
        *out_rc = rc == PTP_CANCELLED ? DS_ERR_CANCELLED : DS_ERR_CONNECT;
        return NULL;
    }

    rc = fuji_setup(r, client_name);
    if (rc) {
        if (rc == PTP_CANCELLED) {
            // Cancelled mid-setup, most likely while the camera waited for OK. The session may
            // already be open on the camera: close it and say goodbye, as ds_close does, so the
            // camera doesn't hold on to it and refuse the next connection.
            emitf(DS_LOG_VERBOSE, "Connecting cancelled during camera setup");
            ptp_report_error(r, "Connecting cancelled", 0);
        } else {
            emitf(DS_LOG_ERROR, "Camera setup failed (%d)", rc);
        }
        ptpip_device_close(r);
        fuji_ptp_close(r);
        free(s);
        atomic_store(&g_current, NULL);
        *out_rc = rc;
        return NULL;
    }

    *out_rc = DS_OK;
    return s;
}

ds_session *ds_open(const char *ip, int port, int mode, const char *client_name, int *out_rc) {
    return ds_open_cancellable(ip, port, mode, client_name, NULL, out_rc);
}

ds_session *ds_open_cancellable(const char *ip, int port, int mode, const char *client_name,
                                ds_open_cancel *cancel, int *out_rc) {
    if (ds_open_cancel_requested(cancel)) { *out_rc = DS_ERR_CANCELLED; return NULL; }
    // The open runs on this thread from start to end, so its checkpoints find its cancel here.
    // GCD reuses threads, so it's set back on every way out.
    ds_open_cancel *prev_cancel = tl_open_cancel;
    tl_open_cancel = cancel;
    jmp_buf jb; jmp_buf *prev = tl_recover;
    if (setjmp(jb)) {
        tl_recover = prev;
        tl_open_cancel = prev_cancel;
        // Leak the half-built session rather than free state libpict may still hold,
        // but close its sockets so the camera sees us go.
        ds_session *half = atomic_exchange(&g_current, NULL);
        if (half != NULL) drop_after_panic(half->r);
        *out_rc = DS_ERR_IO;
        return NULL;
    }
    tl_recover = &jb;
    ds_session *s = open_impl(ip, port, mode, client_name, out_rc);
    tl_recover = prev;
    tl_open_cancel = prev_cancel;
    return s;
}

void ds_close(ds_session *s, int graceful) {
    if (s == NULL) return;
    struct PtpRuntime *r = s->r;
    if (s->poisoned) {
        // Sockets are already closed. Its memory may be mid-update; leave it.
        if (atomic_load(&g_current) == s) atomic_store(&g_current, NULL);
        return;
    }
    if (graceful && !r->io_kill_switch) {
        // Closes the PTP session and sends Fuji's goodbye packet.
        jmp_buf jb; jmp_buf *prev = tl_recover;
        if (setjmp(jb)) {
            tl_recover = prev;
            drop_after_panic(r);
            if (atomic_load(&g_current) == s) atomic_store(&g_current, NULL);
            return;
        }
        tl_recover = &jb;
        ptp_report_error(r, "Closed by app", 0);
        tl_recover = prev;
    } else {
        ptpip_device_close(r);
    }
    fuji_ptp_close(r);
    if (atomic_load(&g_current) == s) atomic_store(&g_current, NULL);
    free(s);
}

const char *ds_camera_name(ds_session *s) { return s ? s->camera_name : ""; }
int ds_camera_state(ds_session *s) { return s ? s->r->priv->camera_state : -1; }

int ds_supports_remote(ds_session *s) {
    if (s == NULL) return 0;
    fujipriv_t *f = s->r->priv;
    if (f->remote_version == -1) return 0;
    switch (f->camera_state) {
        case FUJI_REMOTE_ACCESS:
        case FUJI_MODE_REMOTE_IMG_VIEW:
        case FUJI_MODE_REMOTE_IMG_VIEW_XAPP:
            return 1;
        default:
            // X App handover connections report the gallery mode here but can still
            // switch to live view (libfuji handles the transition).
            return f->transport == FUJI_FEATURE_XAPP_WIRELESS_COMM;
    }
}

static int ds_object_count_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    struct FujiCard *card = fuji_get_card(s->r);
    if (card->object_handle_list != NULL) return (int)card->n_available_objects;
    int n = s->r->priv->num_objects;
    if (n < 0) n = (int)card->n_available_objects;
    return n;
}

static int ds_handle_at_impl(ds_session *s, int index) {
    if (s == NULL) return -1;
    return fuji_to_oh(s->r, index);
}

static int ds_get_object_info_impl(ds_session *s, uint32_t handle, ds_object_info *out) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    struct PtpObjectInfo oi;
    memset(&oi, 0, sizeof(oi));
    ptp_mutex_lock(s->r);
    int rc = ptp_get_object_info(s->r, handle, &oi);
    s->info_handle = rc ? -1 : (int64_t)handle;
    ptp_mutex_unlock(s->r);
    if (rc) return rc;
    memset(out, 0, sizeof(*out));
    out->handle = handle;
    out->format = oi.obj_format;
    out->size = oi.compressed_size;
    strncpy(out->filename, oi.filename, sizeof(out->filename) - 1);
    strncpy(out->date_created, oi.date_created, sizeof(out->date_created) - 1);
    return DS_OK;
}

static int ds_read_partial_impl(ds_session *s, uint32_t handle, uint32_t offset, uint32_t length,
                    uint8_t *out, uint32_t capacity, uint32_t *out_len) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    *out_len = 0;
    ptp_mutex_lock(s->r);
    if (s->info_handle != (int64_t)handle) {
        struct PtpObjectInfo oi;
        int irc = ptp_get_object_info(s->r, (int)handle, &oi);
        if (irc) { s->info_handle = -1; ptp_mutex_unlock(s->r); return irc; }
        s->info_handle = handle;
    }
    int rc = ptp_get_partial_object(s->r, handle, offset, length);
    if (rc == 0) {
        uint32_t n = ptp_get_payload_length(s->r);
        if (n > capacity) n = capacity;
        memcpy(out, ptp_get_payload(s->r), n);
        *out_len = n;
    } else {
        // A failed or timed-out read leaves the camera's state unknown: describe it again next time.
        s->info_handle = -1;
    }
    ptp_mutex_unlock(s->r);
    return rc;
}

static int ds_get_thumbnail_impl(ds_session *s, uint32_t handle, uint8_t **out, uint32_t *out_len) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    *out = NULL;
    *out_len = 0;
    unsigned int offset = 0, length = 0;
    ptp_mutex_lock(s->r);
    int rc = fuji_get_thumb(s->r, (int)handle, &offset, &length);
    s->info_handle = -1; // fuji_get_thumb's own info call isn't always made
    if (rc == 0 && length > 0) {
        uint8_t *buf = malloc(length);
        if (buf == NULL) {
            rc = DS_ERR_RUNTIME;
        } else {
            memcpy(buf, ptp_get_payload(s->r) + offset, length);
            *out = buf;
            *out_len = length;
        }
    } else if (rc == 0) {
        rc = DS_ERR_UNSUPPORTED;
    }
    ptp_mutex_unlock(s->r);
    return rc;
}

static int ds_download_impl(ds_session *s, uint32_t handle, int full_size, const ds_download_opts *opts,
                            ds_chunk_fn fn, ds_progress_fn progress, void *ctx, ds_download_stats *stats) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    s->r->priv->compress_images_for_smartphone = full_size ? 0 : 1;
    s->info_handle = -1;
    return ds_download_run(s->r, &s->dl, handle, opts, fn, progress, ctx, stats);
}

static int ds_get_object_prop_impl(ds_session *s, uint32_t handle, uint32_t prop, uint8_t *out, uint32_t capacity, uint32_t *out_len) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    *out_len = 0;
    struct PtpRuntime *r = s->r;
    ptp_mutex_lock(r);
    struct PtpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.code = PTP_OC_MTP_GetObjectPropValue;
    cmd.param_length = 2;
    cmd.params[0] = handle;
    cmd.params[1] = prop;
    // One read, not Fuji's three retries: an unknown command shouldn't hold the camera for long.
    int saved = r->response_wait_default;
    r->response_wait_default = 0;
    int rc = ptp_send(r, &cmd);
    r->response_wait_default = saved;
    s->info_handle = -1;
    uint16_t type = 0;
    if (rc == 0 && r->data_filled_length >= 12) ptp_read_u16(r->data + 4, &type);
    if (type == PTP_PACKET_TYPE_DATA) {
        uint32_t n = ptp_get_payload_length(r);
        if (n > capacity) n = capacity;
        memcpy(out, ptp_get_payload(r), n);
        *out_len = n;
    }
    ptp_mutex_unlock(r);
    return rc;
}

static int ds_end_downloads_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    ptp_mutex_lock(s->r);
    int rc = ds_download_end(s->r, &s->dl);
    ptp_mutex_unlock(s->r);
    return rc;
}

static int ds_poll_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    s->info_handle = -1;
    return fuji_get_events(s->r);
}

static int ds_liveview_start_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    ptp_mutex_lock(s->r);
    s->info_handle = -1;
    s->dl.d226 = -1; // switching modes may set it
    int rc = fuji_config_liveview(s->r);
    ptp_mutex_unlock(s->r);
    return rc;
}

static int ds_liveview_frame_impl(ds_session *s, const uint8_t **out, uint32_t *out_len) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    *out = NULL;
    *out_len = 0;
    unsigned int size = 0;
    int rc = ptp_fuji_read_liveview_frame(s->r, &size);
    if (rc < 0) return rc;
    if (rc > 0) return DS_OK; // short header read; treat as "no frame yet"
    if (size > 0) {
        *out = s->r->data;
        *out_len = size;
    }
    return DS_OK;
}

static int ds_liveview_stop_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    ptp_mutex_lock(s->r);
    s->info_handle = -1;
    s->dl.d226 = -1; // back in the gallery, setup has set it to 0
    int rc = fuji_end_liveview(s->r);
    // A start that failed part-way leaves no capture to end, and the camera refuses that. The
    // gallery must come back all the same: left in remote mode, the camera refuses to describe
    // every photo after (13 December, ~250 photos skipped). Not over a dead link, though.
    if (rc == 0 || rc == PTP_CHECK_CODE) rc = fuji_config_image_gallery(s->r);
    ptp_mutex_unlock(s->r);
    return rc;
}

static int ds_capture_impl(ds_session *s) {
    if (s == NULL) return DS_ERR_NO_SESSION;
    ptp_mutex_lock(s->r);
    s->info_handle = -1;
    int rc = fuji_capture(s->r);
    ptp_mutex_unlock(s->r);
    return rc;
}

int ds_object_count(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_object_count_impl(s);
    GUARD_END()
    return rc;
}

int ds_handle_at(ds_session *s, int index) {
    GUARD_BEGIN(s)
    int rc = ds_handle_at_impl(s, index);
    GUARD_END()
    return rc;
}

int ds_get_object_info(ds_session *s, uint32_t handle, ds_object_info *out) {
    GUARD_BEGIN(s)
    int rc = ds_get_object_info_impl(s, handle, out);
    GUARD_END()
    return rc;
}

int ds_read_partial(ds_session *s, uint32_t handle, uint32_t offset, uint32_t length,
                    uint8_t *out, uint32_t capacity, uint32_t *out_len) {
    GUARD_BEGIN(s)
    int rc = ds_read_partial_impl(s, handle, offset, length, out, capacity, out_len);
    GUARD_END()
    return rc;
}

int ds_get_thumbnail(ds_session *s, uint32_t handle, uint8_t **out, uint32_t *out_len) {
    GUARD_BEGIN(s)
    int rc = ds_get_thumbnail_impl(s, handle, out, out_len);
    GUARD_END()
    return rc;
}

int ds_download(ds_session *s, uint32_t handle, int full_size, ds_chunk_fn fn, void *ctx) {
    return ds_download_ex(s, handle, full_size, NULL, fn, NULL, ctx, NULL);
}

int ds_download_ex(ds_session *s, uint32_t handle, int full_size, const ds_download_opts *opts,
                   ds_chunk_fn fn, ds_progress_fn progress, void *ctx, ds_download_stats *stats) {
    GUARD_BEGIN(s)
    int rc = ds_download_impl(s, handle, full_size, opts, fn, progress, ctx, stats);
    GUARD_END()
    return rc;
}

int ds_end_downloads(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_end_downloads_impl(s);
    GUARD_END()
    return rc;
}

int ds_get_object_prop(ds_session *s, uint32_t handle, uint32_t prop, uint8_t *out, uint32_t capacity, uint32_t *out_len) {
    GUARD_BEGIN(s)
    int rc = ds_get_object_prop_impl(s, handle, prop, out, capacity, out_len);
    GUARD_END()
    return rc;
}

int ds_is_usable(ds_session *s) {
    if (s == NULL || s->poisoned) return 0;
    return !s->r->io_kill_switch && !s->r->operation_kill_switch;
}

int ds_poll(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_poll_impl(s);
    GUARD_END()
    return rc;
}

int ds_liveview_start(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_liveview_start_impl(s);
    GUARD_END()
    return rc;
}

int ds_liveview_frame(ds_session *s, const uint8_t **out, uint32_t *out_len) {
    GUARD_BEGIN(s)
    int rc = ds_liveview_frame_impl(s, out, out_len);
    GUARD_END()
    return rc;
}

int ds_liveview_stop(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_liveview_stop_impl(s);
    GUARD_END()
    return rc;
}

int ds_capture(ds_session *s) {
    GUARD_BEGIN(s)
    int rc = ds_capture_impl(s);
    GUARD_END()
    return rc;
}
