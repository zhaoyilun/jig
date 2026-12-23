#define _POSIX_C_SOURCE 200809L
/*
 * Minimal audited C11 OS capability shims for Jig (Spec 10 §2.4, T25.4).
 * Linked by C11, QBE, and LLVM backends when OS stdlib wrappers are used.
 */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

int64_t jig_os_fs_read_file_byte_count(const char* path) {
    if (!path) return -1;
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long sz = ftell(f);
    fclose(f);
    return (sz >= 0) ? (int64_t)sz : -1;
}

bool jig_os_fs_write_file_str(const char* path, const char* data) {
    if (!path || !data) return false;
    FILE* f = fopen(path, "wb");
    if (!f) return false;
    size_t n = 0;
    while (data[n] != '\0') n++;
    bool ok = (fwrite(data, 1, n, f) == n);
    fclose(f);
    return ok;
}

uint64_t jig_os_clock_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

bool jig_os_env_has(const char* key) {
    if (!key) return false;
    return getenv(key) != NULL;
}
