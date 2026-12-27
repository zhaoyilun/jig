#define _POSIX_C_SOURCE 200809L
/*
 * Minimal audited C11 OS capability shims for Jig (Spec 10 §2.4, Spec 15 §1.3 & §2.4).
 * Bundled via @embedFile by C11, QBE, and LLVM backends for zero cwd coupling.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __unix__
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

typedef struct {
    const uint8_t* ptr;
    size_t len;
} JigConstSliceU8;

typedef struct {
    uint8_t* ptr;
    size_t len;
} JigSliceU8;

static bool jig_os_copy_cstr(const void* slice_view, char* buf, size_t cap) {
    if (!slice_view || cap == 0) return false;
    const JigConstSliceU8* s = (const JigConstSliceU8*)slice_view;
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

int64_t jig_os_fs_read_into(const void* path_sl, const void* out_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path)) || !out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    size_t total = 0;
    if (out->len > 0) {
        total = fread(out->ptr, 1, out->len, f);
    }
    int err = ferror(f);
    fclose(f);
    return err ? -1 : (int64_t)total;
}

bool jig_os_fs_write_file_str(const void* path_sl, const void* data_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path)) || !data_sl) return false;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr && d->len > 0) return false;
    FILE* f = fopen(path, "wb");
    if (!f) return false;
    bool ok = (d->len == 0) || (fwrite(d->ptr, 1, d->len, f) == d->len);
    fclose(f);
    return ok;
}

bool jig_os_fs_append_str(const void* path_sl, const void* data_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path)) || !data_sl) return false;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr && d->len > 0) return false;
    FILE* f = fopen(path, "ab");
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

int64_t jig_os_env_get_into(const void* key_sl, const void* out_sl) {
    char key[4096];
    if (!jig_os_copy_cstr(key_sl, key, sizeof(key)) || !out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    const char* val = getenv(key);
    if (!val) return -1;
    size_t len = strlen(val);
    if (len > out->len || (!out->ptr && len > 0)) return -1;
    if (len > 0) memcpy(out->ptr, val, len);
    return (int64_t)len;
}

int64_t jig_os_stdout_write_bytes(const void* data_sl) {
    if (!data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr && d->len > 0) return -1;
    if (d->len == 0) return 0;
    size_t written = fwrite(d->ptr, 1, d->len, stdout);
    fflush(stdout);
    return (written == d->len) ? (int64_t)written : -1;
}

int64_t jig_os_stdin_read_line_into(const void* out_sl) {
    if (!out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    size_t n = 0;
    int ch;
    while ((ch = fgetc(stdin)) != EOF) {
        if (ch == '\n') {
            if (n > 0 && out->ptr[n - 1] == '\r') n--;
            return (int64_t)n;
        }
        if (n < out->len) {
            out->ptr[n++] = (uint8_t)ch;
        }
    }
    if (n == 0) return -1;
    return (int64_t)n;
}

static size_t jig_os_read_proc_cmdline(uint8_t* buf, size_t cap) {
    FILE* f = fopen("/proc/self/cmdline", "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap, f);
    fclose(f);
    return n;
}

int64_t jig_os_cli_argc(void) {
    uint8_t buf[32768];
    size_t n = jig_os_read_proc_cmdline(buf, sizeof(buf));
    if (n == 0) return 0;
    int64_t count = 0;
    for (size_t i = 0; i < n; i++) {
        if (buf[i] == '\0') count++;
    }
    if (buf[n - 1] != '\0') count++;
    return count;
}

int64_t jig_os_cli_argv_into(int64_t idx, const void* out_sl) {
    if (idx < 0 || !out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    uint8_t buf[32768];
    size_t n = jig_os_read_proc_cmdline(buf, sizeof(buf));
    if (n == 0) return -1;
    int64_t cur = 0;
    size_t start = 0;
    for (size_t i = 0; i <= n; i++) {
        if (i == n || buf[i] == '\0') {
            if (cur == idx) {
                if (start == n) return -1;
                size_t len = i - start;
                if (len > out->len) return -1;
                if (len > 0) memcpy(out->ptr, buf + start, len);
                return (int64_t)len;
            }
            cur++;
            start = i + 1;
        }
    }
    return -1;
}

#ifdef __unix__
int32_t jig_os_tcp_listen(const uint8_t* host_ptr, size_t host_len, int32_t port) {
    char host[128];
    if (!host_ptr || host_len == 0 || host_len >= sizeof(host) || port < 0 || port > 65535) {
        return -1;
    }
    memcpy(host, host_ptr, host_len);
    host[host_len] = '\0';

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int opt = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        close(fd);
        return -1;
    }
    if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 16) != 0) {
        close(fd);
        return -1;
    }
    return (int32_t)fd;
}

int32_t jig_os_tcp_port(int32_t listener_fd) {
    if (listener_fd < 0) return -1;
    struct sockaddr_in addr;
    socklen_t len = sizeof(addr);
    memset(&addr, 0, sizeof(addr));
    if (getsockname(listener_fd, (struct sockaddr*)&addr, &len) != 0) return -1;
    return (int32_t)ntohs(addr.sin_port);
}

int32_t jig_os_tcp_accept(int32_t listener_fd, int32_t timeout_ms) {
    if (listener_fd < 0) return -1;
    struct pollfd pfd;
    pfd.fd = listener_fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr;
    do {
        pr = poll(&pfd, 1, timeout_ms);
    } while (pr < 0 && errno == EINTR);
    if (pr == 0) return 0; /* timeout */
    if (pr < 0) return -1;
    int cfd;
    do {
        cfd = accept(listener_fd, NULL, NULL);
    } while (cfd < 0 && errno == EINTR);
    return (cfd >= 0) ? (int32_t)cfd : -1;
}

int64_t jig_os_tcp_read(int32_t fd, uint8_t* out_ptr, size_t out_cap, int32_t timeout_ms) {
    if (fd < 0 || !out_ptr || out_cap == 0) return -1;
    if (timeout_ms >= 0) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr;
        do {
            pr = poll(&pfd, 1, timeout_ms);
        } while (pr < 0 && errno == EINTR);
        if (pr <= 0) return -1;
    }
    ssize_t n;
    do {
        n = recv(fd, out_ptr, out_cap, 0);
    } while (n < 0 && errno == EINTR);
    return (int64_t)n;
}

int32_t jig_os_tcp_write_all(int32_t fd, const uint8_t* ptr, size_t len) {
    if (fd < 0 || (!ptr && len > 0)) return -1;
    size_t sent = 0;
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    while (sent < len) {
        ssize_t n;
        do {
            n = send(fd, ptr + sent, len - sent, flags);
        } while (n < 0 && errno == EINTR);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

void jig_os_tcp_close(int32_t fd) {
    if (fd >= 0) {
        close(fd);
    }
}
#endif /* __unix__ */

/*
 * Dynamic 2x-growth Vec(T) / ByteBuf / VecI64 & FixedBufAlloc runtime shims (Spec 16 §1.1-§1.2, M37).
 */
typedef struct {
    uintptr_t ptr_id;
    size_t len;
    size_t cap;
} JigVecHdr;

static bool jig_vec_checked_mul(size_t a, size_t b, size_t* out) {
    if (a != 0 && b > (SIZE_MAX / a)) return false;
    *out = a * b;
    return true;
}

int64_t jig_fixed_buf_alloc(uint8_t* base, size_t cap, size_t* offset, size_t size, size_t align) {
    if (!base || !offset || align == 0 || (align & (align - 1)) != 0) return -1;
    size_t cur = *offset;
    size_t rem = cur & (align - 1);
    size_t aligned = (rem == 0) ? cur : (cur + (align - rem));
    if (aligned < cur || size > cap || aligned > cap - size) return -1;
    *offset = aligned + size;
    return (int64_t)aligned;
}

#ifndef JIG_FREESTANDING
static int64_t jig_vec_grow_to(JigVecHdr* v, size_t min_cap, size_t elem_size) {
    if (!v) return 1;
    if (min_cap <= v->cap) return 0;
    size_t new_cap = (v->cap == 0) ? 8 : v->cap;
    while (new_cap < min_cap) {
        if (new_cap > (SIZE_MAX / 2)) {
            new_cap = min_cap;
            break;
        }
        new_cap *= 2;
    }
    size_t total_bytes = 0;
    if (!jig_vec_checked_mul(new_cap, elem_size, &total_bytes)) return 3; /* Overflow */
    void* old_ptr = (void*)v->ptr_id;
    void* new_ptr = realloc(old_ptr, total_bytes);
    if (!new_ptr) return 1; /* OutOfMemory */
    v->ptr_id = (uintptr_t)new_ptr;
    v->cap = new_cap;
    return 0;
}

int64_t jig_vec_with_capacity(JigVecHdr* out_v, size_t cap, size_t elem_size) {
    if (!out_v) return 1;
    out_v->ptr_id = 0;
    out_v->len = 0;
    out_v->cap = 0;
    if (cap == 0) return 0;
    size_t total_bytes = 0;
    if (!jig_vec_checked_mul(cap, elem_size, &total_bytes)) return 3;
    void* p = calloc(cap, elem_size);
    if (!p) return 1;
    out_v->ptr_id = (uintptr_t)p;
    out_v->cap = cap;
    return 0;
}

void jig_vec_deinit(JigVecHdr* v) {
    if (!v) return;
    if (v->ptr_id != 0) {
        free((void*)v->ptr_id);
        v->ptr_id = 0;
    }
    v->len = 0;
    v->cap = 0;
}

void jig_vec_clear(JigVecHdr* v) {
    if (v) v->len = 0;
}

void jig_vec_truncate(JigVecHdr* v, size_t new_len) {
    if (!v) return;
    if (new_len > v->len) abort();
    v->len = new_len;
}

int64_t jig_vec_u8_push(JigVecHdr* v, uint8_t item) {
    if (!v) return 1;
    if (v->len == v->cap) {
        int64_t err = jig_vec_grow_to(v, v->len + 1, sizeof(uint8_t));
        if (err != 0) return err;
    }
    ((uint8_t*)v->ptr_id)[v->len] = item;
    v->len += 1;
    return 0;
}

void jig_vec_u8_pop(JigVecHdr* v, void* out_opt) {
    if (!v || !out_opt) return;
    if (v->len == 0 || v->ptr_id == 0) {
        *(int64_t*)out_opt = 0LL;
        return;
    }
    v->len -= 1;
    *(int64_t*)out_opt = 1LL;
    *((uint8_t*)out_opt + 8) = ((const uint8_t*)v->ptr_id)[v->len];
}

int64_t jig_vec_u8_append_slice(JigVecHdr* v, const void* src_sl) {
    if (!v || !src_sl) return 1;
    const JigConstSliceU8* s = (const JigConstSliceU8*)src_sl;
    if (s->len == 0) return 0;
    if (s->len > SIZE_MAX - v->len) return 3;
    size_t needed = v->len + s->len;
    if (needed > v->cap) {
        int64_t err = jig_vec_grow_to(v, needed, sizeof(uint8_t));
        if (err != 0) return err;
    }
    memcpy(((uint8_t*)v->ptr_id) + v->len, s->ptr, s->len);
    v->len = needed;
    return 0;
}

void jig_vec_as_slice(const JigVecHdr* v, void* out_sl) {
    if (!out_sl) return;
    struct { void* ptr; size_t len; }* sl = out_sl;
    if (!v) {
        sl->ptr = NULL;
        sl->len = 0;
        return;
    }
    sl->ptr = (void*)v->ptr_id;
    sl->len = v->len;
}

int64_t jig_vec_i64_push(JigVecHdr* v, int64_t item) {
    if (!v) return 1;
    if (v->len == v->cap) {
        int64_t err = jig_vec_grow_to(v, v->len + 1, sizeof(int64_t));
        if (err != 0) return err;
    }
    ((int64_t*)v->ptr_id)[v->len] = item;
    v->len += 1;
    return 0;
}

void jig_vec_i64_pop(JigVecHdr* v, void* out_opt) {
    if (!v || !out_opt) return;
    if (v->len == 0 || v->ptr_id == 0) {
        *(int64_t*)out_opt = 0LL;
        return;
    }
    v->len -= 1;
    *(int64_t*)out_opt = 1LL;
    *(int64_t*)((uint8_t*)out_opt + 8) = ((const int64_t*)v->ptr_id)[v->len];
}

int64_t jig_vec_i64_get(const JigVecHdr* v, size_t idx) {
    if (!v || !v->ptr_id || idx >= v->len) abort();
    return ((const int64_t*)v->ptr_id)[idx];
}

void jig_vec_i64_set(JigVecHdr* v, size_t idx, int64_t val) {
    if (!v || !v->ptr_id || idx >= v->len) abort();
    ((int64_t*)v->ptr_id)[idx] = val;
}
#endif /* !JIG_FREESTANDING */

/* M38 T38.3: Exact bit-manipulation runtime helpers (branchless/UB-free, handles x == 0). */
uint64_t jig_bit_bswap(uint64_t x, uint64_t bits) {
    if (bits == 16) {
        uint16_t v = (uint16_t)x;
        return (uint64_t)__builtin_bswap16(v);
    }
    if (bits == 32) {
        uint32_t v = (uint32_t)x;
        return (uint64_t)__builtin_bswap32(v);
    }
    return (uint64_t)__builtin_bswap64(x);
}

uint64_t jig_bit_clz(uint64_t x, uint64_t bits) {
    uint64_t mask = (bits >= 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
    uint64_t v = x & mask;
    if (v == 0) return bits;
    uint64_t lz64 = (uint64_t)__builtin_clzll(v);
    return lz64 - (64ULL - bits);
}

uint64_t jig_bit_ctz(uint64_t x, uint64_t bits) {
    uint64_t mask = (bits >= 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
    uint64_t v = x & mask;
    if (v == 0) return bits;
    return (uint64_t)__builtin_ctzll(v);
}

uint64_t jig_bit_popcount(uint64_t x, uint64_t bits) {
    uint64_t mask = (bits >= 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
    uint64_t v = x & mask;
    return (uint64_t)__builtin_popcountll(v);
}

/* ==================== M39: Streaming FS, Subprocess & Args/Env ==================== */

static int jig_os_saved_argc = 0;
static const char* const* jig_os_saved_argv = NULL;

void jig_os_set_args(int argc, const char* const* argv) {
    jig_os_saved_argc = argc;
    jig_os_saved_argv = argv;
}

uint64_t jig_os_args_count(void) {
    return (jig_os_saved_argc > 0) ? (uint64_t)jig_os_saved_argc : 0ULL;
}

int64_t jig_os_args_get_into(uint64_t idx, const void* out_sl) {
    if (!out_sl || !jig_os_saved_argv || idx >= (uint64_t)jig_os_saved_argc) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    const char* arg = jig_os_saved_argv[idx];
    if (!arg) return -1;
    size_t n = strlen(arg);
    if (n > out->len) n = out->len;
    if (n > 0 && out->ptr) memcpy(out->ptr, arg, n);
    return (int64_t)n;
}

#ifndef JIG_FREESTANDING
bool jig_os_args_get_vec(uint64_t idx, JigVecHdr* out_buf) {
    if (!out_buf || !jig_os_saved_argv || idx >= (uint64_t)jig_os_saved_argc) return false;
    const char* arg = jig_os_saved_argv[idx];
    if (!arg) return false;
    size_t n = strlen(arg);
    JigConstSliceU8 sl = { (const uint8_t*)arg, n };
    return jig_vec_u8_append_slice(out_buf, &sl) == 0;
}

bool jig_os_env_get_vec(const void* key_sl, JigVecHdr* out_buf) {
    if (!out_buf) return false;
    char key[1024];
    if (!jig_os_copy_cstr(key_sl, key, sizeof(key))) return false;
    const char* val = getenv(key);
    if (!val) return false;
    size_t n = strlen(val);
    JigConstSliceU8 sl = { (const uint8_t*)val, n };
    return jig_vec_u8_append_slice(out_buf, &sl) == 0;
}
#endif

#if defined(__unix__) && !defined(JIG_FREESTANDING)
static int32_t jig_errno_to_fs_err(int e) {
    if (e == ENOENT) return -1;
    if (e == EACCES || e == EPERM) return -2;
    if (e == EEXIST) return -3;
    if (e == EINVAL || e == ENAMETOOLONG) return -6;
    return -4;
}

int32_t jig_os_fs_open(const void* path_sl, int32_t mode) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    int flags = O_RDONLY;
    if (mode == 1) flags = O_WRONLY | O_CREAT | O_TRUNC;
    else if (mode == 2) flags = O_WRONLY | O_CREAT | O_APPEND;
    else if (mode == 3) flags = O_RDWR | O_CREAT;
    int fd = open(path, flags, 0644);
    if (fd < 0) return jig_errno_to_fs_err(errno);
    return (int32_t)fd;
}

int64_t jig_os_fs_read(int32_t fd, const void* buf_sl) {
    if (fd < 0 || !buf_sl) return -5;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    if (out->len == 0) return 0;
    if (!out->ptr) return -4;
    for (;;) {
        ssize_t n = read(fd, out->ptr, out->len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -4;
        }
        return (int64_t)n;
    }
}

int64_t jig_os_fs_write_all(int32_t fd, const void* data_sl) {
    if (fd < 0 || !data_sl) return -5;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (d->len == 0) return 0;
    if (!d->ptr) return -4;
    size_t written = 0;
    while (written < d->len) {
        ssize_t n = write(fd, d->ptr + written, d->len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -4;
        }
        if (n == 0) return -4;
        written += (size_t)n;
    }
    return 0;
}

int64_t jig_os_fs_seek(int32_t fd, int64_t offset, int32_t whence) {
    if (fd < 0) return -5;
    int w = SEEK_SET;
    if (whence == 1) w = SEEK_CUR;
    else if (whence == 2) w = SEEK_END;
    off_t res = lseek(fd, (off_t)offset, w);
    if (res < 0) return -4;
    return (int64_t)res;
}

int64_t jig_os_fs_stat_size(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    struct stat st;
    if (stat(path, &st) != 0) return (int64_t)jig_errno_to_fs_err(errno);
    return (int64_t)st.st_size;
}

int32_t jig_os_fs_stat_is_dir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    struct stat st;
    if (stat(path, &st) != 0) return jig_errno_to_fs_err(errno);
    return S_ISDIR(st.st_mode) ? 1 : 0;
}

int32_t jig_os_fs_mkdir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    if (mkdir(path, 0755) != 0) return jig_errno_to_fs_err(errno);
    return 0;
}

int32_t jig_os_fs_unlink(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    if (unlink(path) != 0) {
        if (errno == EISDIR && rmdir(path) == 0) return 0;
        return jig_errno_to_fs_err(errno);
    }
    return 0;
}

uint64_t jig_os_fs_open_dir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return 0;
    DIR* d = opendir(path);
    return (uint64_t)(uintptr_t)d;
}

int64_t jig_os_fs_next_dir_into(uint64_t handle, const void* out_sl) {
    if (handle == 0 || !out_sl) return -5;
    DIR* d = (DIR*)(uintptr_t)handle;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    for (;;) {
        errno = 0;
        struct dirent* ent = readdir(d);
        if (!ent) return (errno != 0) ? -4 : 0;
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t n = strlen(ent->d_name);
        if (n > out->len) n = out->len;
        if (n > 0 && out->ptr) memcpy(out->ptr, ent->d_name, n);
        return (int64_t)n;
    }
}

void jig_os_fs_close(int32_t fd) {
    if (fd >= 0) close(fd);
}

void jig_os_fs_dir_close(uint64_t handle) {
    if (handle != 0) closedir((DIR*)(uintptr_t)handle);
}

/* M39 T39.2: Subprocess spawn with direct argv (zero shell invocation) & separate pipes */
typedef struct {
    const JigConstSliceU8* ptr;
    size_t len;
} JigSliceOfSlices;

typedef struct {
    int32_t* ptr;
    size_t len;
} JigSliceI32;

static int32_t jig_os_proc_spawn_cargv(char* const* cargv, const void* out_fds_sl) {
    if (!cargv || !cargv[0] || !out_fds_sl) return -1;
    const JigSliceI32* out = (const JigSliceI32*)out_fds_sl;
    if (!out->ptr || out->len < 4) return -1;
    int in_p[2] = { -1, -1 };
    int out_p[2] = { -1, -1 };
    int err_p[2] = { -1, -1 };
    if (pipe(in_p) != 0) return -2;
    if (pipe(out_p) != 0) { close(in_p[0]); close(in_p[1]); return -2; }
    if (pipe(err_p) != 0) { close(in_p[0]); close(in_p[1]); close(out_p[0]); close(out_p[1]); return -2; }

    pid_t pid = fork();
    if (pid < 0) {
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        return -1;
    }
    if (pid == 0) {
        dup2(in_p[0], STDIN_FILENO);
        dup2(out_p[1], STDOUT_FILENO);
        dup2(err_p[1], STDERR_FILENO);
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        execvp(cargv[0], cargv);
        _exit(127);
    }
    close(in_p[0]);
    close(out_p[1]);
    close(err_p[1]);
    out->ptr[0] = (int32_t)pid;
    out->ptr[1] = (int32_t)in_p[1];
    out->ptr[2] = (int32_t)out_p[0];
    out->ptr[3] = (int32_t)err_p[0];
    return 0;
}

int32_t jig_os_proc_spawn(const void* argv_sl, const void* out_fds_sl) {
    if (!argv_sl) return -1;
    const JigSliceOfSlices* av = (const JigSliceOfSlices*)argv_sl;
    if (!av->ptr || av->len == 0 || av->len > 256) return -1;
    char** cargv = (char**)calloc(av->len + 1, sizeof(char*));
    if (!cargv) return -1;
    for (size_t i = 0; i < av->len; i++) {
        size_t n = av->ptr[i].len;
        cargv[i] = (char*)malloc(n + 1);
        if (!cargv[i]) {
            for (size_t j = 0; j < i; j++) free(cargv[j]);
            free(cargv);
            return -1;
        }
        if (n > 0 && av->ptr[i].ptr) memcpy(cargv[i], av->ptr[i].ptr, n);
        cargv[i][n] = '\0';
    }
    cargv[av->len] = NULL;
    int32_t rc = jig_os_proc_spawn_cargv(cargv, out_fds_sl);
    for (size_t i = 0; i < av->len; i++) free(cargv[i]);
    free(cargv);
    return rc;
}

int32_t jig_os_proc_spawn1(const void* prog_sl, const void* out_fds_sl) {
    char p0[4096];
    if (!jig_os_copy_cstr(prog_sl, p0, sizeof(p0))) return -1;
    char* cargv[2] = { p0, NULL };
    return jig_os_proc_spawn_cargv(cargv, out_fds_sl);
}

int32_t jig_os_proc_spawn2(const void* prog_sl, const void* arg1_sl, const void* out_fds_sl) {
    char p0[4096];
    char p1[4096];
    if (!jig_os_copy_cstr(prog_sl, p0, sizeof(p0))) return -1;
    if (!jig_os_copy_cstr(arg1_sl, p1, sizeof(p1))) return -1;
    char* cargv[3] = { p0, p1, NULL };
    return jig_os_proc_spawn_cargv(cargv, out_fds_sl);
}

int64_t jig_os_proc_write_fd(int32_t fd, const void* data_sl) {
    if (fd < 0 || !data_sl) return -3;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (d->len == 0) return 0;
    if (!d->ptr) return -3;
    size_t written = 0;
    while (written < d->len) {
        ssize_t n = write(fd, d->ptr + written, d->len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -3;
        }
        if (n == 0) break;
        written += (size_t)n;
    }
    return (int64_t)written;
}

int64_t jig_os_proc_read_fd(int32_t fd, const void* buf_sl) {
    if (fd < 0 || !buf_sl) return -4;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    if (out->len == 0) return 0;
    if (!out->ptr) return -4;
    for (;;) {
        ssize_t n = read(fd, out->ptr, out->len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -4;
        }
        return (int64_t)n;
    }
}

void jig_os_proc_close_fd(int32_t fd) {
    if (fd >= 0) close(fd);
}

int32_t jig_os_proc_wait(int32_t pid, int32_t stdin_fd, int32_t stdout_fd, int32_t stderr_fd) {
    if (stdin_fd >= 0) close(stdin_fd);
    if (stdout_fd >= 0) close(stdout_fd);
    if (stderr_fd >= 0) close(stderr_fd);
    if (pid <= 0) return -5;
    int status = 0;
    for (;;) {
        pid_t r = waitpid((pid_t)pid, &status, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -5;
        }
        break;
    }
    if (WIFEXITED(status)) return (int32_t)WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return (int32_t)(128 + WTERMSIG(status));
    return -5;
}

void jig_os_proc_kill_and_wait(int32_t pid, int32_t stdin_fd, int32_t stdout_fd, int32_t stderr_fd) {
    if (stdin_fd >= 0) close(stdin_fd);
    if (stdout_fd >= 0) close(stdout_fd);
    if (stderr_fd >= 0) close(stderr_fd);
    if (pid <= 0) return;
    kill((pid_t)pid, SIGTERM);
    int status = 0;
    for (;;) {
        pid_t r = waitpid((pid_t)pid, &status, 0);
        if (r < 0 && errno == EINTR) continue;
        break;
    }
}
#endif /* __unix__ && !JIG_FREESTANDING */
