// Small, Swift-friendly wrapper around libfuji/libpict.
//
// Every function here is blocking and must be called from ONE thread at a time
// (CameraSession runs them all on its own serial queue). The only exceptions are
// ds_set_cancel(), the ds_open_cancel_* functions and ds_install_callbacks(), which are
// safe from any thread.

#ifndef DS_BRIDGE_H
#define DS_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Log levels passed to the log callback.
enum {
    DS_LOG_VERBOSE = 0,
    DS_LOG_INFO = 1,   // short human-readable status ("Press OK on the camera")
    DS_LOG_ERROR = 2,
};

/// Error codes (mirror libpict's enum PtpRuntimeError).
enum {
    DS_OK = 0,
    DS_ERR_IO = -5,
    DS_ERR_RUNTIME = -6,
    DS_ERR_UNSUPPORTED = -7,
    DS_ERR_CHECK_CODE = -8,   // camera answered, but with a non-OK PTP response
    DS_ERR_CANCELLED = -9,
    DS_ERR_IGNORED = -10,     // the camera didn't answer in time (libpict's PTP_COMMAND_IGNORED)
    DS_ERR_CLOSED = -11,      // the camera closed the connection or said goodbye (PTP_CLOSED)
    DS_ERR_CONNECT = -100,    // TCP connection to the camera failed
    DS_ERR_NO_SESSION = -101,
};

/// How we reached the camera.
enum {
    /// Camera started its access point after a Bluetooth handover (X App style, newer bodies).
    DS_MODE_XAPP = 0,
    /// Camera's own "Wireless communication" menu (older / legacy bodies).
    DS_MODE_LEGACY_WIFI = 1,
};

typedef void (*ds_log_fn)(int level, const char *message);

/// Install the log sink. Safe to call any time.
void ds_install_callbacks(ds_log_fn log);

/// Ask any running blocking operation to stop at its next checkpoint. An open made with
/// ds_open_cancellable doesn't listen to this; it has its own ds_open_cancel.
void ds_set_cancel(int cancel);

typedef struct ds_session ds_session;

/// Connect to the camera's command port and run the full libfuji setup.
/// On failure returns NULL and writes an error code to *out_rc.
ds_session *ds_open(const char *ip, int port, int mode, const char *client_name, int *out_rc);

/// Stops one open early. An open can wait minutes for OK to be pressed on the camera, and the
/// person may cancel, or the app start another open, meanwhile. Make one per open.
typedef struct ds_open_cancel ds_open_cancel;
ds_open_cancel *ds_open_cancel_new(void);
/// Safe from any thread. The open stops at its next checkpoint with DS_ERR_CANCELLED.
void ds_open_cancel_request(ds_open_cancel *cancel);
int ds_open_cancel_requested(ds_open_cancel *cancel);
void ds_open_cancel_free(ds_open_cancel *cancel);

/// ds_open that stops when `cancel` is requested, and only then: ds_set_cancel, meant for the
/// work of a live session, doesn't reach it. A cancelled open that got far enough to open a
/// session on the camera closes it properly (the camera's goodbye) before returning.
ds_session *ds_open_cancellable(const char *ip, int port, int mode, const char *client_name,
                                ds_open_cancel *cancel, int *out_rc);

/// Disconnect. graceful=1 closes the PTP session and sends Fuji's goodbye packet.
void ds_close(ds_session *s, int graceful);

/// Name the camera reported during the handshake (e.g. "X-M5").
const char *ds_camera_name(ds_session *s);

/// Camera state (libfuji FUJI_* camera state) after setup.
int ds_camera_state(ds_session *s);

/// 1 if this connection can switch to remote shooting / live view.
int ds_supports_remote(ds_session *s);

/// Number of objects the camera exposes in the gallery, or a negative error.
int ds_object_count(ds_session *s);

/// Object handle for a 0-based gallery index, or -1.
int ds_handle_at(ds_session *s, int index);

typedef struct {
    uint32_t handle;
    uint16_t format;          // PTP object format (0x3801 = JPEG, 0x300D = MOV, 0xB103 = RAF ...)
    uint32_t size;            // bytes
    char filename[64];        // e.g. DSCF1234.JPG
    char date_created[32];    // PTP date string, e.g. 20261212T153000
} ds_object_info;

int ds_get_object_info(ds_session *s, uint32_t handle, ds_object_info *out);

/// Read `length` bytes starting at `offset`. *out_len receives the number of bytes copied.
int ds_read_partial(ds_session *s, uint32_t handle, uint32_t offset, uint32_t length,
                    uint8_t *out, uint32_t capacity, uint32_t *out_len);

/// Fetch the camera-made thumbnail. On success *out is malloc'd; free with ds_free.
int ds_get_thumbnail(ds_session *s, uint32_t handle, uint8_t **out, uint32_t *out_len);

/// Return non-zero from the callback to abort the download.
typedef int (*ds_chunk_fn)(void *ctx, const uint8_t *data, uint32_t length, uint32_t offset, uint32_t total);

/// Download a whole file. full_size=0 lets the camera shrink JPEGs for phones.
/// Same as ds_download_ex with the default strategy (GetPartialObject, 1 MiB at a time).
int ds_download(ds_session *s, uint32_t handle, int full_size, ds_chunk_fn fn, void *ctx);

/// How a file is fetched.
enum {
    /// GetPartialObject, chunk_size bytes per request (libfuji's way, with 1 MiB).
    DS_DL_PARTIAL = 0,
    /// The whole file in one GetPartialObject (pieces of DS_DL_MAX_CHUNK beyond that).
    DS_DL_WHOLE = 1,
    /// Standard GetObject (0x1009). Files too big for one transaction, and resumes, fall back
    /// to DS_DL_WHOLE. A camera that refuses it fails with DS_ERR_CHECK_CODE.
    DS_DL_GET_OBJECT = 2,
    /// GetPartialObject in the size the camera's 0xD235 suggests, read once per connection, as
    /// X App does before its whole-file read. chunk_size when it gives nothing usable.
    DS_DL_CAMERA_WINDOW = 3,
};

#define DS_DL_DEFAULT_CHUNK (1u << 20)
/// The biggest single request: under libpict's 64 MB cap on one transaction, with room for headers.
#define DS_DL_MAX_CHUNK (60u << 20)

typedef struct {
    int strategy;            // DS_DL_*
    /// Bytes per request for DS_DL_PARTIAL, the fallback for DS_DL_CAMERA_WINDOW (0 = 1 MiB).
    uint32_t chunk_size;
    /// Resume: carry on from this byte (rounded down to 512), if the file still has expected_size
    /// bytes. Otherwise it starts over at 0 (the first chunk callback then has offset 0).
    uint32_t start_offset;
    uint32_t expected_size;
    /// 1: set 0xD226 before every file and back to 2 after, as libfuji does. 0: write it only when
    /// it changes and leave it for the next file; end the batch with ds_end_downloads.
    int compress_per_file;
} ds_download_opts;

/// Where the time went, for the log. Times in microseconds.
typedef struct {
    uint32_t size;           // file size, as the camera described it
    uint32_t start_offset;   // where this download started (0 unless resumed)
    uint32_t received;       // bytes handed to the chunk callback
    uint32_t requests;       // data requests answered
    int strategy;            // what was actually used, after any fallback
    uint32_t window;         // bytes asked for per request
    uint32_t camera_window;  // the camera's 0xD235 window, if it gave a usable one
    uint64_t setup_us;       // property changes before GetObjectInfo (0xD226 / 0xD227)
    uint64_t info_us;        // GetObjectInfo
    uint64_t first_ttfb_us;  // first request: sent until its first bytes arrived
    uint64_t first_us;       // first request: sent until all its data was in
    uint32_t first_bytes;    // how much that request brought
    uint64_t ttfb_rest_us;   // the other requests' time to first byte, added up
    uint64_t data_us;        // first request sent until the last data was in
    uint64_t total_us;       // the whole call
} ds_download_stats;

/// Called as data arrives, with the file's bytes received so far (including any resumed part).
typedef void (*ds_progress_fn)(void *ctx, uint32_t done, uint32_t total);

/// ds_download with a chosen strategy, progress as bytes arrive, and timing. opts, progress
/// and stats may be NULL. stats is filled in on failure too, as far as it got.
/// A stop (ds_set_cancel) in the middle of a request with more than 1 MiB still to come stops
/// reading at once; that leaves the connection unusable (see ds_is_usable), so reconnect.
int ds_download_ex(ds_session *s, uint32_t handle, int full_size, const ds_download_opts *opts,
                   ds_chunk_fn fn, ds_progress_fn progress, void *ctx, ds_download_stats *stats);

/// After a batch of downloads with compress_per_file = 0: puts 0xD226 back to 0.
int ds_end_downloads(ds_session *s);

/// 0 once the connection can't be used any more (it broke, or a stop cut a download short).
int ds_is_usable(ds_session *s);

/// Diagnostics: MTP GetObjectPropValue (0x9803) for one object, e.g. 0xDC04 (ObjectSize).
/// Waits for one read (about 5 s) instead of libfuji's retries. *out_len is 0 if the answer
/// carried no data. A camera that ignores it leaves the connection unusable (ds_is_usable).
int ds_get_object_prop(ds_session *s, uint32_t handle, uint32_t prop, uint8_t *out, uint32_t capacity, uint32_t *out_len);

/// Poll camera events. Doubles as a keep-alive.
int ds_poll(ds_session *s);

/// Remote shooting.
int ds_liveview_start(ds_session *s);
/// On success *out points to a JPEG frame valid until the next ds_* call (do not free).
/// Returns DS_OK with *out_len == 0 when no frame was ready.
int ds_liveview_frame(ds_session *s, const uint8_t **out, uint32_t *out_len);
int ds_liveview_stop(ds_session *s);
int ds_capture(ds_session *s);

void ds_free(void *p);

#ifdef __cplusplus
}
#endif

#endif
