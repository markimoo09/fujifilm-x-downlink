// Mac command-line smoke test for App/Bridge against a real camera or vcam.
// Build + run: Tools/smoketest.sh [ip] [xapp|legacy]
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ds_bridge.h"

static int verbose = 0;

static void log_sink(int level, const char *msg) {
    if (level == DS_LOG_VERBOSE && !verbose) return;
    const char *tag = level == DS_LOG_ERROR ? "ERR " : level == DS_LOG_INFO ? "INFO" : "dbg ";
    printf("[%s] %s\n", tag, msg);
}

struct sink { FILE *f; uint32_t got; };
static int on_chunk(void *ctx, const uint8_t *data, uint32_t len, uint32_t offset, uint32_t total) {
    struct sink *s = ctx;
    fwrite(data, 1, len, s->f);
    s->got = offset + len;
    (void)total;
    return 0;
}

#define CHECK(label, rc) do { if ((rc) != 0) { printf("FAIL %s: %d\n", label, (rc)); failures++; } else { printf("ok   %s\n", label); } } while (0)

int main(int argc, char **argv) {
    const char *ip = argc > 1 ? argv[1] : "127.0.0.1";
    int mode = (argc > 2 && !strcmp(argv[2], "legacy")) ? DS_MODE_LEGACY_WIFI : DS_MODE_XAPP;
    verbose = getenv("VERBOSE") != NULL;
    int failures = 0;

    ds_install_callbacks(log_sink);
    int rc = 0;
    ds_session *s = ds_open(ip, 55740, mode, "Darkslide-smoke", &rc);
    if (s == NULL) { printf("FAIL open: %d\n", rc); return 1; }
    printf("ok   open: camera='%s' state=%d remote=%d\n", ds_camera_name(s), ds_camera_state(s), ds_supports_remote(s));

    int n = ds_object_count(s);
    printf("ok   object count: %d\n", n);
    if (n <= 0) failures++;

    uint32_t first_jpeg = 0;
    for (int i = 0; i < n && i < 8; i++) {
        int h = ds_handle_at(s, i);
        ds_object_info oi;
        rc = ds_get_object_info(s, (uint32_t)h, &oi);
        if (rc) { printf("FAIL info[%d] handle %d: %d\n", i, h, rc); failures++; continue; }
        printf("     [%d] handle=%u %s fmt=0x%04x size=%u date=%s\n", i, oi.handle, oi.filename, oi.format, oi.size, oi.date_created);
        if (!first_jpeg && oi.format == 0x3801) first_jpeg = oi.handle;
    }

    if (first_jpeg) {
        uint8_t *thumb = NULL; uint32_t tlen = 0;
        rc = ds_get_thumbnail(s, first_jpeg, &thumb, &tlen);
        printf("%s thumbnail: rc=%d len=%u%s\n", rc ? "FAIL" : "ok  ", rc, tlen,
               (tlen > 2 && thumb[0] == 0xFF && thumb[1] == 0xD8) ? " (JPEG)" : "");
        if (rc) failures++;
        ds_free(thumb);

        static uint8_t head[65536];
        uint32_t hlen = 0;
        rc = ds_read_partial(s, first_jpeg, 0, sizeof(head), head, sizeof(head), &hlen);
        printf("%s header read: rc=%d len=%u\n", rc ? "FAIL" : "ok  ", rc, hlen);
        if (rc) failures++;

        struct sink sk = { fopen("/tmp/darkslide-smoke.jpg", "wb"), 0 };
        rc = ds_download(s, first_jpeg, 1, on_chunk, &sk);
        fclose(sk.f);
        printf("%s download: rc=%d bytes=%u -> /tmp/darkslide-smoke.jpg\n", rc ? "FAIL" : "ok  ", rc, sk.got);
        if (rc) failures++;
    }

    if (ds_supports_remote(s) && getenv("SKIP_LIVEVIEW") == NULL) {
        rc = ds_liveview_start(s);
        CHECK("liveview start", rc);
        if (rc == 0) {
            int frames = 0;
            for (int i = 0; i < 2000 && frames < 3; i++) {
                const uint8_t *f; uint32_t flen;
                if (ds_liveview_frame(s, &f, &flen)) break;
                if (flen) frames++;
            }
            printf("%s liveview frames: %d\n", frames ? "ok  " : "FAIL", frames);
            if (!frames) failures++;
            CHECK("liveview stop", ds_liveview_stop(s));
        }
    }

    ds_close(s, 1);
    printf("%s\n", failures ? "SMOKE TEST FAILED" : "SMOKE TEST PASSED");
    return failures ? 1 : 0;
}
