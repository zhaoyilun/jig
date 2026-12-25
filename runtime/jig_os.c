#define _POSIX_C_SOURCE 200809L
/*
 * Minimal audited C11 OS capability shims for Jig (Spec 10 §2.4, T25.4).
 * Linked by C11, QBE, and LLVM backends when OS stdlib wrappers are used.
 */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct {
    const uint8_t* ptr;
    size_t len;
} JigOsSlice;

static bool jig_os_copy_cstr(const void* slice_view, char* buf, size_t cap) {
    if (!slice_view || cap == 0) return false;
    const JigOsSlice* s = (const JigOsSlice*)slice_view;
    if (!s->ptr || s->len >= cap) return false;
    memcpy(buf, s->ptr, s->len);
    buf[s->len] = '\0';
    return true;
}

int64_t jig_os_fs_read_file_byte_count(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -1;
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long sz = ftell(f);
    fclose(f);
    return (sz >= 0) ? (int64_t)sz : -1;
}

bool jig_os_fs_write_file_str(const void* path_sl, const void* data_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path)) || !data_sl) return false;
    const JigOsSlice* d = (const JigOsSlice*)data_sl;
    if (!d->ptr && d->len > 0) return false;
    FILE* f = fopen(path, "wb");
    if (!f) return false;
    bool ok = (d->len == 0) || (fwrite(d->ptr, 1, d->len, f) == d->len);
    fclose(f);
    return ok;
}

uint64_t jig_os_clock_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

bool jig_os_env_has(const void* key_sl) {
    char key[4096];
    if (!jig_os_copy_cstr(key_sl, key, sizeof(key))) return false;
    return getenv(key) != NULL;
}
