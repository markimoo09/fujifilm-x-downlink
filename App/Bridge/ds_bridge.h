// Small, Swift-friendly wrapper around libfuji/libpict.
//
// Every function here is blocking and must be called from ONE thread at a time
// (CameraSession runs them all on its own serial queue). The only exceptions are
// ds_set_cancel() and ds_install_callbacks(), which are safe from any thread.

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

/// Ask any running blocking operation to stop at its next checkpoint.
void ds_set_cancel(int cancel);

typedef struct ds_session ds_session;

/// Connect to the camera's command port and run the full libfuji setup.
/// On failure returns NULL and writes an error code to *out_rc.
ds_session *ds_open(const char *ip, int port, int mode, const char *client_name, int *out_rc);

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
int ds_download(ds_session *s, uint32_t handle, int full_size, ds_chunk_fn fn, void *ctx);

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
