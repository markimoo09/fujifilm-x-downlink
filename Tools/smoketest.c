// Mac command-line smoke test for App/Bridge against a real camera or vcam.
// Build + run: Tools/smoketest.sh [ip] [xapp|legacy]
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ds_bridge.h"

static int verbose = 0;
static int d226_writes = 0; // SetDevicePropValue 0xD226 seen in the log

static void log_sink(int level, const char *msg) {
    if (strstr(msg, "Sending 1016") && strstr(msg, "(53798")) d226_writes++;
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

// A download into memory, checked against the reference copy.
struct mem {
    uint8_t *buf; uint32_t cap; uint32_t first_offset; int calls; int bad;
    int cancel_after; // ask for a stop after this many chunks (0 = never)
    int progress_calls; uint32_t last_done; int progress_backwards;
    uint32_t cancel_at_bytes; // ask for a stop once progress passes this (0 = never)
};
static void on_mem_progress(void *ctx, uint32_t done, uint32_t total) {
    struct mem *m = ctx;
    (void)total;
    if (done < m->last_done) m->progress_backwards = 1;
    m->last_done = done;
    m->progress_calls++;
    if (m->cancel_at_bytes && done >= m->cancel_at_bytes) ds_set_cancel(1);
}
static int on_mem_chunk(void *ctx, const uint8_t *data, uint32_t len, uint32_t offset, uint32_t total) {
    struct mem *m = ctx;
    (void)total;
    if (m->calls++ == 0) m->first_offset = offset;
    if ((uint64_t)offset + len > m->cap) { m->bad = 1; return 1; }
    memcpy(m->buf + offset, data, len);
    if (m->cancel_after && m->calls >= m->cancel_after) ds_set_cancel(1);
    return 0;
}

static uint8_t *read_file(const char *path, uint32_t *len) {
    FILE *f = fopen(path, "rb");
    if (f == NULL) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)n);
    *len = (uint32_t)fread(b, 1, (size_t)n, f);
    fclose(f);
    return b;
}

// Every download strategy brings the same bytes as the standard one.
static int check_strategies(ds_session *s, uint32_t handle, const uint8_t *ref, uint32_t ref_len) {
    struct { const char *name; int strategy; uint32_t chunk; } all[] = {
        { "GetPartialObject 1 MiB", DS_DL_PARTIAL, 1u << 20 },
        { "GetPartialObject 4 MiB", DS_DL_PARTIAL, 4u << 20 },
        { "GetPartialObject 16 MiB", DS_DL_PARTIAL, 16u << 20 },
        { "GetPartialObject 300 KB", DS_DL_PARTIAL, 300000 },
        { "whole file", DS_DL_WHOLE, 0 },
        { "GetObject", DS_DL_GET_OBJECT, 0 },
        { "camera window (8 MiB)", DS_DL_CAMERA_WINDOW, 8u << 20 },
        { "camera window (again)", DS_DL_CAMERA_WINDOW, 8u << 20 },
    };
    int failures = 0;
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) {
        struct mem m = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16 };
        ds_download_opts o = { .strategy = all[i].strategy, .chunk_size = all[i].chunk, .compress_per_file = 1 };
        ds_download_stats st;
        int rc = ds_download_ex(s, handle, 1, &o, on_mem_chunk, on_mem_progress, &m, &st);
        int same = rc == 0 && st.received == ref_len && memcmp(m.buf, ref, ref_len) == 0
                   && m.last_done == ref_len && !m.progress_backwards;
        printf("%s %-24s rc=%d %u bytes, %u x %u, %d progress, info %llu ms, first byte %llu ms, first %llu ms, total %.2f s, %.2f MB/s\n",
               same ? "ok  " : "FAIL", all[i].name, rc, st.received, st.requests, st.window, m.progress_calls,
               (unsigned long long)st.info_us / 1000, (unsigned long long)st.first_ttfb_us / 1000,
               (unsigned long long)st.first_us / 1000, st.total_us / 1e6,
               st.total_us ? st.received / (double)st.total_us : 0);
        if (!same) failures++;
        free(m.buf);
    }

    // A batch: 0xD226 written once for three files, then put back to 0 at the end.
    {
        ds_end_downloads(s); // start from 0, wherever the per-file downloads left it
        int before = d226_writes, ok = 1;
        for (int i = 0; i < 3; i++) {
            struct mem m = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16 };
            ds_download_opts o = { .strategy = DS_DL_PARTIAL, .chunk_size = 1u << 20, .compress_per_file = 0 };
            int rc = ds_download_ex(s, handle, i == 2 ? 0 : 1, &o, on_mem_chunk, NULL, &m, NULL);
            if (rc != 0 || memcmp(m.buf, ref, ref_len) != 0) ok = 0;
            free(m.buf);
        }
        int during = d226_writes - before;
        int erc = ds_end_downloads(s);
        int after = d226_writes - before;
        // vcam is an X App camera: 2 for the first two (full size), 1 for the third, 0 at the end.
        ok = ok && erc == 0 && during == 2 && after == 3;
        printf("%s batch of 3: 0xD226 written %d times, %d with the end (rc %d)\n", ok ? "ok  " : "FAIL", during, after, erc);
        if (!ok) failures++;
    }

    // Resume halfway: only the second half is asked for, and it matches.
    {
        uint32_t half = ref_len / 2;
        struct mem m = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16 };
        memcpy(m.buf, ref, half);
        ds_download_opts o = { .strategy = DS_DL_PARTIAL, .chunk_size = 1u << 20, .start_offset = half, .expected_size = ref_len };
        ds_download_stats st;
        int rc = ds_download_ex(s, handle, 1, &o, on_mem_chunk, NULL, &m, &st);
        uint32_t at = half & ~511u;
        int ok = rc == 0 && m.first_offset == at && st.start_offset == at && st.received == ref_len - at
                 && memcmp(m.buf, ref, ref_len) == 0;
        printf("%s resume at %u: rc=%d, first chunk at %u, %u bytes\n", ok ? "ok  " : "FAIL", half, rc, m.first_offset, st.received);
        if (!ok) failures++;
        // A file whose size changed starts over.
        struct mem m2 = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16 };
        o.expected_size = ref_len + 1;
        rc = ds_download_ex(s, handle, 1, &o, on_mem_chunk, NULL, &m2, &st);
        ok = rc == 0 && m2.first_offset == 0 && st.received == ref_len && memcmp(m2.buf, ref, ref_len) == 0;
        printf("%s resume of a changed file starts over: rc=%d, first chunk at %u\n", ok ? "ok  " : "FAIL", rc, m2.first_offset);
        if (!ok) failures++;
        free(m.buf);
        free(m2.buf);
    }

    // Stopping a 1 MiB download between requests leaves the connection usable.
    if (ref_len > 3u << 20) {
        struct mem m = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16, .cancel_after = 2 };
        ds_download_opts o = { .strategy = DS_DL_PARTIAL, .chunk_size = 1u << 20 };
        int rc = ds_download_ex(s, handle, 1, &o, on_mem_chunk, NULL, &m, NULL);
        ds_set_cancel(0);
        ds_object_info oi;
        int irc = ds_get_object_info(s, handle, &oi);
        int ok = rc == DS_ERR_CANCELLED && irc == 0 && oi.size == ref_len && ds_is_usable(s);
        printf("%s stop between requests: rc=%d, then info rc=%d, usable %d\n", ok ? "ok  " : "FAIL", rc, irc, ds_is_usable(s));
        if (!ok) failures++;
        free(m.buf);
    }
    return failures;
}

// Stopping in the middle of a big request stops at once and gives up the connection.
// Leaves the session unusable, so it runs last.
static int check_cut(ds_session *s, uint32_t handle, uint32_t ref_len) {
    if (ref_len <= 3u << 20) return 0;
    struct mem m = { .buf = calloc(1, ref_len + 16), .cap = ref_len + 16, .cancel_at_bytes = 512u * 1024u };
    ds_download_opts o = { .strategy = DS_DL_WHOLE };
    ds_download_stats st;
    int rc = ds_download_ex(s, handle, 1, &o, on_mem_chunk, on_mem_progress, &m, &st);
    ds_set_cancel(0);
    int ok = rc == DS_ERR_CANCELLED && m.calls == 0 && !ds_is_usable(s) && st.total_us < 3000000;
    printf("%s stop inside a whole-file request: rc=%d after %.2f s, %u bytes on screen, usable %d\n", ok ? "ok  " : "FAIL",
           rc, st.total_us / 1e6, m.last_done, ds_is_usable(s));
    free(m.buf);
    return ok ? 0 : 1;
}

#define CHECK(label, rc) do { if ((rc) != 0) { printf("FAIL %s: %d\n", label, (rc)); failures++; } else { printf("ok   %s\n", label); } } while (0)

int main(int argc, char **argv) {
    const char *ip = argc > 1 ? argv[1] : "127.0.0.1";
    int mode = (argc > 2 && !strcmp(argv[2], "legacy")) ? DS_MODE_LEGACY_WIFI : DS_MODE_XAPP;
    verbose = getenv("VERBOSE") != NULL;
    setvbuf(stdout, NULL, _IOLBF, 0);
    int failures = 0;

    ds_install_callbacks(log_sink);
    int rc = 0;
    int port = getenv("PORT") ? atoi(getenv("PORT")) : 55740;
    ds_session *s = ds_open(ip, port, mode, "Downlink-smoke", &rc);
    if (s == NULL) { printf("FAIL open: %d\n", rc); return 1; }
    printf("ok   open: camera='%s' state=%d remote=%d\n", ds_camera_name(s), ds_camera_state(s), ds_supports_remote(s));

    int n = ds_object_count(s);
    printf("ok   object count: %d\n", n);
    if (n <= 0) failures++;

    uint32_t first_jpeg = 0, ref_len = 0;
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

        struct sink sk = { fopen("/tmp/downlink-smoke.jpg", "wb"), 0 };
        rc = ds_download(s, first_jpeg, 1, on_chunk, &sk);
        fclose(sk.f);
        printf("%s download: rc=%d bytes=%u -> /tmp/downlink-smoke.jpg\n", rc ? "FAIL" : "ok  ", rc, sk.got);
        if (rc) failures++;

        uint8_t *ref = rc ? NULL : read_file("/tmp/downlink-smoke.jpg", &ref_len);
        if (ref != NULL && ref_len > 0) failures += check_strategies(s, first_jpeg, ref, ref_len);
        free(ref);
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

    if (first_jpeg) {
        // Informational: what the camera says to MTP GetObjectPropValue(ObjectSize).
        uint8_t val[16]; uint32_t vlen = 0;
        rc = ds_get_object_prop(s, first_jpeg, 0xDC04, val, sizeof(val), &vlen);
        unsigned long long size = 0;
        for (uint32_t i = 0; i < vlen && i < 8; i++) size |= (unsigned long long)val[i] << (8 * i);
        printf("     0x9803 ObjectSize: rc=%d, %u bytes, value %llu, usable %d\n", rc, vlen, size, ds_is_usable(s));
    }

    if (first_jpeg && ref_len > 0 && ds_is_usable(s)) failures += check_cut(s, first_jpeg, ref_len);

    ds_close(s, 1);
    printf("%s\n", failures ? "SMOKE TEST FAILED" : "SMOKE TEST PASSED");
    return failures ? 1 : 0;
}
