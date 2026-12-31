#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#else
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>
#include <io.h>
#include <direct.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <errno.h>
#include <process.h>
#endif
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
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <netdb.h>
#include <pthread.h>
#include <sys/un.h>
#include <unistd.h>
#include <dlfcn.h>
#ifdef __linux__
#include <sys/epoll.h>
#include <sys/eventfd.h>
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#include <sys/event.h>
#endif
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

void jig_os_fs_chmod_exec(const void* path_sl) {
#ifndef _WIN32
    char pbuf[4096];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return;
    (void)chmod(pbuf, 0755);
#else
    (void)path_sl;
#endif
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
#ifdef _WIN32
    LARGE_INTEGER freq, cnt;
    if (!QueryPerformanceFrequency(&freq) || freq.QuadPart <= 0) return 0;
    if (!QueryPerformanceCounter(&cnt)) return 0;
    uint64_t q = (uint64_t)cnt.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
    return (q / f) * 1000000000ULL + ((q % f) * 1000000000ULL) / f;
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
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

int64_t jig_os_stderr_write_bytes(const void* data_sl) {
    if (!data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr && d->len > 0) return -1;
    if (d->len == 0) return 0;
    size_t written = fwrite(d->ptr, 1, d->len, stderr);
    fflush(stderr);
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

#ifndef _WIN32
static size_t jig_os_read_proc_cmdline(uint8_t* buf, size_t cap) {
    FILE* f = fopen("/proc/self/cmdline", "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap, f);
    fclose(f);
    return n;
}
#endif

uint64_t jig_os_args_count(void);
int64_t jig_os_args_get_into(uint64_t idx, const void* out_sl);

int64_t jig_os_cli_argc(void) {
#ifdef _WIN32
    uint64_t n = jig_os_args_count();
    return (int64_t)n;
#else
    uint8_t buf[32768];
    size_t n = jig_os_read_proc_cmdline(buf, sizeof(buf));
    if (n == 0) return (int64_t)jig_os_args_count();
    int64_t count = 0;
    for (size_t i = 0; i < n; i++) {
        if (buf[i] == '\0') count++;
    }
    if (buf[n - 1] != '\0') count++;
    return count;
#endif
}

int64_t jig_os_cli_argv_into(int64_t idx, const void* out_sl) {
    if (idx < 0 || !out_sl) return -1;
#ifdef _WIN32
    return jig_os_args_get_into((uint64_t)idx, out_sl);
#else
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    uint8_t buf[32768];
    size_t n = jig_os_read_proc_cmdline(buf, sizeof(buf));
    if (n == 0) return jig_os_args_get_into((uint64_t)idx, out_sl);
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
#endif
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

static inline uint64_t jig_swar_popcnt64(uint64_t x) {
    x = x - ((x >> 1) & 0x5555555555555555ULL);
    x = (x & 0x3333333333333333ULL) + ((x >> 2) & 0x3333333333333333ULL);
    return (((x + (x >> 4)) & 0x0F0F0F0F0F0F0F0FULL) * 0x0101010101010101ULL) >> 56;
}
uint64_t jig_bit_popcount(uint64_t x, uint64_t bits) {
    uint64_t mask = (bits >= 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
    uint64_t v = x & mask;
    return jig_swar_popcnt64(v);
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

void jig_os_stdout_flush(void) {
    fflush(stdout);
}

size_t jig_os_raw_alloc(size_t n) {
    void* p = calloc(n ? n : 1, 1);
    return (size_t)(uintptr_t)p;
}

size_t jig_os_raw_realloc(size_t p, size_t n) {
    void* np = realloc((void*)(uintptr_t)p, n ? n : 1);
    return (size_t)(uintptr_t)np;
}

void jig_os_raw_free(size_t p) {
    if (p != 0) free((void*)(uintptr_t)p);
}

uint8_t jig_os_raw_load_u8(size_t p, size_t idx) {
    return ((const uint8_t*)(uintptr_t)p)[idx];
}

void jig_os_raw_store_u8(size_t p, size_t idx, uint8_t v) {
    ((uint8_t*)(uintptr_t)p)[idx] = v;
}

int64_t jig_os_raw_load_i64(size_t p, size_t idx) {
    return ((const int64_t*)(uintptr_t)p)[idx];
}

void jig_os_raw_store_i64(size_t p, size_t idx, int64_t v) {
    ((int64_t*)(uintptr_t)p)[idx] = v;
}

uint64_t jig_os_raw_load_u64(size_t p, size_t idx) {
    return ((const uint64_t*)(uintptr_t)p)[idx];
}

void jig_os_raw_store_u64(size_t p, size_t idx, uint64_t v) {
    ((uint64_t*)(uintptr_t)p)[idx] = v;
}

void jig_os_raw_memmove(size_t dst, size_t dst_off, size_t src, size_t src_off, size_t len) {
    if (len == 0) return;
    memmove(((uint8_t*)(uintptr_t)dst) + dst_off, ((const uint8_t*)(uintptr_t)src) + src_off, len);
}

void jig_os_raw_copy_from_slice(size_t dst, size_t dst_off, const void* src_sl) {
    if (!src_sl) return;
    const JigConstSliceU8* s = (const JigConstSliceU8*)src_sl;
    if (!s->ptr || s->len == 0) return;
    memcpy(((uint8_t*)(uintptr_t)dst) + dst_off, s->ptr, s->len);
}

int64_t jig_os_net_tcp_read_nb_raw(int32_t fd, size_t dst, size_t off, size_t max_len) {
    if (fd < 0 || dst == 0 || max_len == 0) return -1;
    for (;;) {
        ssize_t n = recv(fd, ((uint8_t*)(uintptr_t)dst) + off, max_len, 0);
        if (n >= 0) return (int64_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

int64_t jig_os_net_tcp_write_nb_raw(int32_t fd, size_t src, size_t off, size_t len) {
    if (fd < 0 || src == 0 || len == 0) return 0;
    for (;;) {
        ssize_t n = send(fd, ((const uint8_t*)(uintptr_t)src) + off, len, MSG_NOSIGNAL);
        if (n >= 0) return (int64_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

#endif /* __unix__ && !JIG_FREESTANDING */

/* ==================== M45: Atomics, Threads, Mutex & MPMC Channel ==================== */

static int jig_map_memorder(int32_t order) {
    switch (order) {
        case 0: return __ATOMIC_RELAXED;
        case 1: return __ATOMIC_ACQUIRE;
        case 2: return __ATOMIC_RELEASE;
        case 3: return __ATOMIC_ACQ_REL;
        default: return __ATOMIC_SEQ_CST;
    }
}

int64_t jig_os_atomic_load_i64(const void* ptr, int32_t order) {
    if (!ptr) return 0;
    return __atomic_load_n((const int64_t*)ptr, jig_map_memorder(order));
}

void jig_os_atomic_store_i64(void* ptr, int64_t val, int32_t order) {
    if (!ptr) return;
    __atomic_store_n((int64_t*)ptr, val, jig_map_memorder(order));
}

int64_t jig_os_atomic_cas_i64(void* ptr, int64_t expected, int64_t desired, int32_t ok_order, int32_t fail_order) {
    if (!ptr) return 0;
    int64_t exp = expected;
    bool ok = __atomic_compare_exchange_n((int64_t*)ptr, &exp, desired, false,
                                          jig_map_memorder(ok_order),
                                          jig_map_memorder(fail_order));
    return ok ? 1 : 0;
}

int64_t jig_os_atomic_rmw_i64(void* ptr, int32_t op, int64_t val, int32_t order) {
    if (!ptr) return 0;
    int mo = jig_map_memorder(order);
    switch (op) {
        case 0: return __atomic_fetch_add((int64_t*)ptr, val, mo);
        case 1: return __atomic_fetch_sub((int64_t*)ptr, val, mo);
        case 2: return __atomic_fetch_and((int64_t*)ptr, val, mo);
        case 3: return __atomic_fetch_or((int64_t*)ptr, val, mo);
        case 4: return __atomic_fetch_xor((int64_t*)ptr, val, mo);
        default: return __atomic_exchange_n((int64_t*)ptr, val, mo);
    }
}

#if defined(__unix__) && !defined(JIG_FREESTANDING)

typedef struct {
    pthread_t tid;
    int32_t arity;
    void* fn_ptr;
    int64_t a0;
    int64_t a1;
    int64_t a2;
    int64_t result;
} JigThreadState;

static void* jig_thread_trampoline(void* raw) {
    JigThreadState* st = (JigThreadState*)raw;
    if (st->arity == 1) {
        int64_t (*fn1)(int64_t) = (int64_t (*)(int64_t))st->fn_ptr;
        st->result = fn1(st->a0);
    } else if (st->arity == 2) {
        int64_t (*fn2)(int64_t, int64_t) = (int64_t (*)(int64_t, int64_t))st->fn_ptr;
        st->result = fn2(st->a0, st->a1);
    } else {
        int64_t (*fn3)(int64_t, int64_t, int64_t) = (int64_t (*)(int64_t, int64_t, int64_t))st->fn_ptr;
        st->result = fn3(st->a0, st->a1, st->a2);
    }
    return NULL;
}

uint64_t jig_os_thread_spawn1(uint64_t fn_addr, int64_t a0) {
    if (fn_addr == 0) return 0;
    JigThreadState* st = (JigThreadState*)calloc(1, sizeof(JigThreadState));
    if (!st) return 0;
    st->arity = 1;
    st->fn_ptr = (void*)(uintptr_t)fn_addr;
    st->a0 = a0;
    if (pthread_create(&st->tid, NULL, jig_thread_trampoline, st) != 0) {
        free(st);
        return 0;
    }
    return (uint64_t)(uintptr_t)st;
}

uint64_t jig_os_thread_spawn2(uint64_t fn_addr, int64_t a0, int64_t a1) {
    if (fn_addr == 0) return 0;
    JigThreadState* st = (JigThreadState*)calloc(1, sizeof(JigThreadState));
    if (!st) return 0;
    st->arity = 2;
    st->fn_ptr = (void*)(uintptr_t)fn_addr;
    st->a0 = a0;
    st->a1 = a1;
    if (pthread_create(&st->tid, NULL, jig_thread_trampoline, st) != 0) {
        free(st);
        return 0;
    }
    return (uint64_t)(uintptr_t)st;
}

uint64_t jig_os_thread_spawn3(uint64_t fn_addr, int64_t a0, int64_t a1, int64_t a2) {
    if (fn_addr == 0) return 0;
    JigThreadState* st = (JigThreadState*)calloc(1, sizeof(JigThreadState));
    if (!st) return 0;
    st->arity = 3;
    st->fn_ptr = (void*)(uintptr_t)fn_addr;
    st->a0 = a0;
    st->a1 = a1;
    st->a2 = a2;
    if (pthread_create(&st->tid, NULL, jig_thread_trampoline, st) != 0) {
        free(st);
        return 0;
    }
    return (uint64_t)(uintptr_t)st;
}

int64_t jig_os_thread_join(uint64_t state_id) {
    if (state_id == 0) return 0;
    JigThreadState* st = (JigThreadState*)(uintptr_t)state_id;
    pthread_join(st->tid, NULL);
    int64_t res = st->result;
    free(st);
    return res;
}

/* Safe OS Mutex backing stdlib/sync.jig */
typedef struct {
    pthread_mutex_t mu;
    int64_t value;
} JigMutex;

uint64_t jig_os_mutex_create(int64_t init_val) {
    JigMutex* m = (JigMutex*)calloc(1, sizeof(JigMutex));
    if (!m) return 0;
    if (pthread_mutex_init(&m->mu, NULL) != 0) {
        free(m);
        return 0;
    }
    m->value = init_val;
    return (uint64_t)(uintptr_t)m;
}

int64_t jig_os_mutex_lock_get(uint64_t id) {
    if (id == 0) return 0;
    JigMutex* m = (JigMutex*)(uintptr_t)id;
    pthread_mutex_lock(&m->mu);
    return m->value;
}

void jig_os_mutex_unlock_set(uint64_t id, int64_t val) {
    if (id == 0) return;
    JigMutex* m = (JigMutex*)(uintptr_t)id;
    m->value = val;
    pthread_mutex_unlock(&m->mu);
}

void jig_os_mutex_destroy(uint64_t id) {
    if (id == 0) return;
    JigMutex* m = (JigMutex*)(uintptr_t)id;
    pthread_mutex_destroy(&m->mu);
    free(m);
}

/* Bounded MPMC Channel backing stdlib/sync.jig (supports 3-word payloads like ByteBuf) */
typedef struct {
    int64_t a;
    int64_t b;
    int64_t c;
} JigChanSlot;

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t not_empty;
    pthread_cond_t not_full;
    JigChanSlot* ring;
    size_t cap;
    size_t head;
    size_t tail;
    size_t count;
    int closed;
} JigChan;

uint64_t jig_os_chan_create(size_t cap) {
    if (cap == 0) cap = 1;
    JigChan* ch = (JigChan*)calloc(1, sizeof(JigChan));
    if (!ch) return 0;
    ch->ring = (JigChanSlot*)calloc(cap, sizeof(JigChanSlot));
    if (!ch->ring) { free(ch); return 0; }
    ch->cap = cap;
    pthread_mutex_init(&ch->mu, NULL);
    pthread_cond_init(&ch->not_empty, NULL);
    pthread_cond_init(&ch->not_full, NULL);
    return (uint64_t)(uintptr_t)ch;
}

int32_t jig_os_chan_send3(uint64_t ch_id, int64_t a, int64_t b, int64_t c) {
    if (ch_id == 0) return -1;
    JigChan* ch = (JigChan*)(uintptr_t)ch_id;
    pthread_mutex_lock(&ch->mu);
    while (ch->count == ch->cap && !ch->closed) {
        pthread_cond_wait(&ch->not_full, &ch->mu);
    }
    if (ch->closed) {
        pthread_mutex_unlock(&ch->mu);
        return -1;
    }
    ch->ring[ch->tail].a = a;
    ch->ring[ch->tail].b = b;
    ch->ring[ch->tail].c = c;
    ch->tail = (ch->tail + 1) % ch->cap;
    ch->count += 1;
    pthread_cond_signal(&ch->not_empty);
    pthread_mutex_unlock(&ch->mu);
    return 0;
}

int64_t jig_os_buf_init(const void* vp, size_t cap) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return 1;
    v->ptr_id = 0; v->len = 0; v->cap = 0;
    if (cap == 0) return 0;
    uint8_t* p = (uint8_t*)malloc(cap);
    if (!p) return 1;
    v->ptr_id = (size_t)(uintptr_t)p;
    v->cap = cap;
    return 0;
}

int64_t jig_os_buf_push(const void* vp, uint8_t b) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return 1;
    if (v->len == v->cap) {
        size_t ncap = (v->cap == 0) ? 8 : (v->cap * 2);
        uint8_t* np = (uint8_t*)realloc((void*)(uintptr_t)v->ptr_id, ncap);
        if (!np) return 1;
        v->ptr_id = (size_t)(uintptr_t)np;
        v->cap = ncap;
    }
    ((uint8_t*)(uintptr_t)v->ptr_id)[v->len] = b;
    v->len += 1;
    return 0;
}

uint8_t jig_os_buf_get(const void* vp, size_t idx) {
    const JigVecHdr* v = (const JigVecHdr*)vp;
    if (!v || v->ptr_id == 0 || idx >= v->len) abort();
    return ((const uint8_t*)(uintptr_t)v->ptr_id)[idx];
}

void jig_os_buf_set(const void* vp, size_t idx, uint8_t val) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v || v->ptr_id == 0 || idx >= v->len) abort();
    ((uint8_t*)(uintptr_t)v->ptr_id)[idx] = val;
}

void jig_os_buf_deinit(const void* vp) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return;
    if (v->ptr_id != 0) {
        free((void*)(uintptr_t)v->ptr_id);
        v->ptr_id = 0;
    }
    v->len = 0;
    v->cap = 0;
}

int32_t jig_os_chan_send_buf(uint64_t ch_id, const JigVecHdr* msg) {
    if (!msg) return -1;
    int32_t rc = jig_os_chan_send3(ch_id, (int64_t)msg->ptr_id, (int64_t)msg->len, (int64_t)msg->cap);
    if (rc != 0 && msg->ptr_id != 0) {
        free((void*)msg->ptr_id);
    }
    return rc;
}

int32_t jig_os_chan_recv3(uint64_t ch_id, const void* out_sl) {
    if (ch_id == 0 || !out_sl) return -1;
    struct { int64_t* ptr; size_t len; }* sl = (void*)out_sl;
    if (!sl->ptr || sl->len < 3) return -1;
    JigChan* ch = (JigChan*)(uintptr_t)ch_id;
    pthread_mutex_lock(&ch->mu);
    while (ch->count == 0 && !ch->closed) {
        pthread_cond_wait(&ch->not_empty, &ch->mu);
    }
    if (ch->count == 0 && ch->closed) {
        pthread_mutex_unlock(&ch->mu);
        return -1;
    }
    JigChanSlot item = ch->ring[ch->head];
    ch->head = (ch->head + 1) % ch->cap;
    ch->count -= 1;
    pthread_cond_signal(&ch->not_full);
    pthread_mutex_unlock(&ch->mu);
    sl->ptr[0] = item.a;
    sl->ptr[1] = item.b;
    sl->ptr[2] = item.c;
    return 0;
}

int32_t jig_os_chan_try_recv3(uint64_t ch_id, const void* out_sl) {
    if (ch_id == 0 || !out_sl) return -1;
    struct { int64_t* ptr; size_t len; }* sl = (void*)out_sl;
    if (!sl->ptr || sl->len < 3) return -1;
    JigChan* ch = (JigChan*)(uintptr_t)ch_id;
    pthread_mutex_lock(&ch->mu);
    if (ch->count == 0) {
        int cl = ch->closed;
        pthread_mutex_unlock(&ch->mu);
        return cl ? -1 : 0;
    }
    JigChanSlot item = ch->ring[ch->head];
    ch->head = (ch->head + 1) % ch->cap;
    ch->count -= 1;
    pthread_cond_signal(&ch->not_full);
    pthread_mutex_unlock(&ch->mu);
    sl->ptr[0] = item.a;
    sl->ptr[1] = item.b;
    sl->ptr[2] = item.c;
    return 1;
}

void jig_os_chan_close(uint64_t ch_id) {
    if (ch_id == 0) return;
    JigChan* ch = (JigChan*)(uintptr_t)ch_id;
    pthread_mutex_lock(&ch->mu);
    ch->closed = 1;
    pthread_cond_broadcast(&ch->not_empty);
    pthread_cond_broadcast(&ch->not_full);
    pthread_mutex_unlock(&ch->mu);
}

void jig_os_chan_destroy(uint64_t ch_id) {
    if (ch_id == 0) return;
    JigChan* ch = (JigChan*)(uintptr_t)ch_id;
    pthread_cond_destroy(&ch->not_empty);
    pthread_cond_destroy(&ch->not_full);
    pthread_mutex_destroy(&ch->mu);
    free(ch->ring);
    free(ch);
}

/* ==================== M46: epoll/kqueue Poller, Non-blocking, IPv6, UDP, AF_UNIX ==================== */

int32_t jig_os_net_set_nonblocking(int32_t fd, bool nb) {
    if (fd < 0) return -1;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    if (nb) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    return (fcntl(fd, F_SETFL, flags) == 0) ? 0 : -1;
}

/* Non-blocking accept: returns fd >= 0, -2 on EAGAIN/EWOULDBLOCK, -1 on error */
int32_t jig_os_net_tcp_accept_nb(int32_t listen_fd) {
    if (listen_fd < 0) return -1;
    for (;;) {
        int cfd = accept(listen_fd, NULL, NULL);
        if (cfd >= 0) {
            int yes = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
            jig_os_net_set_nonblocking(cfd, true);
            return cfd;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

/* Non-blocking read: returns bytes >= 0 (0 = EOF), -2 on EAGAIN/EWOULDBLOCK, -1 on error */
int64_t jig_os_net_tcp_read_nb(int32_t fd, const void* buf_sl) {
    if (fd < 0 || !buf_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    if (!out->ptr || out->len == 0) return 0;
    for (;;) {
        ssize_t n = recv(fd, out->ptr, out->len, 0);
        if (n >= 0) return (int64_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

/* Non-blocking write: returns bytes >= 0, -2 on EAGAIN/EWOULDBLOCK, -1 on error */
int64_t jig_os_net_tcp_write_nb(int32_t fd, const void* data_sl) {
    if (fd < 0 || !data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr || d->len == 0) return 0;
    for (;;) {
        ssize_t n = send(fd, d->ptr, d->len, MSG_NOSIGNAL);
        if (n >= 0) return (int64_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

/* Dual-stack IPv6 TCP listener (IPV6_V6ONLY = 0) */
int32_t jig_os_net_tcp_listen_v6(uint16_t port) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    int no = 0;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof(no));
    struct sockaddr_in6 addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin6_family = AF_INET6;
    addr.sin6_addr = in6addr_any;
    addr.sin6_port = htons(port);
    if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 512) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* UDP IPv4 loopback/any bind, send_to, recv_from */
int32_t jig_os_net_udp_bind(uint16_t port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int32_t jig_os_net_local_port(int32_t fd) {
    if (fd < 0) return -1;
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    if (getsockname(fd, (struct sockaddr*)&ss, &slen) != 0) return -1;
    if (ss.ss_family == AF_INET) {
        return (int32_t)ntohs(((struct sockaddr_in*)&ss)->sin_port);
    }
    if (ss.ss_family == AF_INET6) {
        return (int32_t)ntohs(((struct sockaddr_in6*)&ss)->sin6_port);
    }
    return -1;
}

int64_t jig_os_net_udp_send_to_loopback(int32_t fd, uint16_t port, const void* data_sl) {
    if (fd < 0 || !data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    dst.sin_port = htons(port);
    ssize_t n = sendto(fd, d->ptr, d->len, 0, (struct sockaddr*)&dst, sizeof(dst));
    return (n < 0) ? -1 : (int64_t)n;
}

int64_t jig_os_net_udp_recv_from(int32_t fd, const void* buf_sl, const void* out_port_sl) {
    if (fd < 0 || !buf_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    struct sockaddr_in src;
    socklen_t slen = sizeof(src);
    ssize_t n = recvfrom(fd, out->ptr, out->len, 0, (struct sockaddr*)&src, &slen);
    if (n < 0) return -1;
    if (out_port_sl) {
        const JigSliceI32* psl = (const JigSliceI32*)out_port_sl;
        if (psl->ptr && psl->len >= 1) {
            psl->ptr[0] = (int32_t)ntohs(src.sin_port);
        }
    }
    return (int64_t)n;
}

/* AF_UNIX domain sockets */
int32_t jig_os_net_unix_listen(const void* path_sl) {
    char path[108];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -1;
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    if (bind(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 64) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int32_t jig_os_net_unix_connect(const void* path_sl) {
    char path[108];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* epoll (Linux) / kqueue (BSD/macOS) / poll fallback Poller */
int32_t jig_os_poller_create(void) {
#ifdef __linux__
    return epoll_create1(EPOLL_CLOEXEC);
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
    return kqueue();
#else
    return -1;
#endif
}

int32_t jig_os_poller_add(int32_t pfd, int32_t fd, uint64_t token, int32_t interest) {
    if (pfd < 0 || fd < 0) return -1;
#ifdef __linux__
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.data.u64 = token;
    ev.events = 0;
    if (interest == 0 || interest == 2) ev.events |= EPOLLIN;
    if (interest == 1 || interest == 2) ev.events |= EPOLLOUT;
    return epoll_ctl(pfd, EPOLL_CTL_ADD, fd, &ev);
#else
    (void)token; (void)interest;
    return -1;
#endif
}

int32_t jig_os_poller_mod(int32_t pfd, int32_t fd, uint64_t token, int32_t interest) {
    if (pfd < 0 || fd < 0) return -1;
#ifdef __linux__
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.data.u64 = token;
    ev.events = 0;
    if (interest == 0 || interest == 2) ev.events |= EPOLLIN;
    if (interest == 1 || interest == 2) ev.events |= EPOLLOUT;
    return epoll_ctl(pfd, EPOLL_CTL_MOD, fd, &ev);
#else
    (void)token; (void)interest;
    return -1;
#endif
}

int32_t jig_os_poller_del(int32_t pfd, int32_t fd) {
    if (pfd < 0 || fd < 0) return -1;
#ifdef __linux__
    return epoll_ctl(pfd, EPOLL_CTL_DEL, fd, NULL);
#else
    return -1;
#endif
}

/* Wait and unpack events into parallel slices: tokens[i], flags[i] (bit0=read, bit1=write, bit2=hup, bit3=err) */
int32_t jig_os_poller_wait(int32_t pfd, const void* tokens_sl, const void* flags_sl, int32_t timeout_ms) {
    if (pfd < 0 || !tokens_sl || !flags_sl) return -1;
    struct { uint64_t* ptr; size_t len; }* tsl = (void*)tokens_sl;
    const JigSliceI32* fsl = (const JigSliceI32*)flags_sl;
    if (!tsl->ptr || !fsl->ptr) return -1;
    size_t max_ev = tsl->len < fsl->len ? tsl->len : fsl->len;
    if (max_ev == 0) return 0;
    if (max_ev > 256) max_ev = 256;
#ifdef __linux__
    struct epoll_event evs[256];
    int n = -1;
    for (;;) {
        n = epoll_wait(pfd, evs, (int)max_ev, timeout_ms);
        if (n < 0 && errno == EINTR) continue;
        break;
    }
    if (n < 0) return -1;
    for (int i = 0; i < n; i++) {
        tsl->ptr[i] = evs[i].data.u64;
        int32_t fl = 0;
        if (evs[i].events & EPOLLIN) fl |= 1;
        if (evs[i].events & EPOLLOUT) fl |= 2;
        if (evs[i].events & (EPOLLHUP | EPOLLRDHUP)) fl |= 4;
        if (evs[i].events & EPOLLERR) fl |= 8;
        fsl->ptr[i] = fl;
    }
    return n;
#else
    (void)timeout_ms;
    return -1;
#endif
}

void jig_os_poller_close(int32_t pfd) {
    if (pfd >= 0) close(pfd);
}

#endif /* __unix__ && !JIG_FREESTANDING */

/* ==================== Wave 23-28: Math, Rand, Time, OS, RwLock, TCP Client/DNS ==================== */
#if !defined(JIG_FREESTANDING)
#include <math.h>
double jig_math_sqrt(double x) { return sqrt(x); }
double jig_math_sin(double x) { return sin(x); }
double jig_math_cos(double x) { return cos(x); }
double jig_math_tan(double x) { return tan(x); }
double jig_math_exp(double x) { return exp(x); }
double jig_math_log(double x) { return log(x); }
double jig_math_pow(double x, double y) { return pow(x, y); }
double jig_math_floor(double x) { return floor(x); }
double jig_math_ceil(double x) { return ceil(x); }
double jig_math_fabs(double x) { return fabs(x); }
double jig_math_atan2(double y, double x) { return atan2(y, x); }
bool jig_math_isnan(double x) { return isnan(x) != 0; }
bool jig_math_isinf(double x) { return isinf(x) != 0; }
void jig_os_exit(int32_t code) { exit(code); }
#endif

#if defined(__unix__) && !defined(JIG_FREESTANDING)
#include <sched.h>
#include <netdb.h>

int64_t jig_os_rand_bytes(const void* out_sl) {
    if (!out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    if (out->len == 0) return 0;
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) return -1;
    size_t got = 0;
    while (got < out->len) {
        ssize_t n = read(fd, out->ptr + got, out->len - got);
        if (n <= 0) { close(fd); return -1; }
        got += (size_t)n;
    }
    close(fd);
    return (int64_t)got;
}

int64_t jig_os_clock_wall_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

void jig_os_sleep_ms(int64_t ms) {
    if (ms <= 0) return;
    struct timespec ts;
    ts.tv_sec = (time_t)(ms / 1000);
    ts.tv_nsec = (long)((ms % 1000) * 1000000LL);
    nanosleep(&ts, NULL);
}

int64_t jig_os_getcwd_into(const void* out_sl) {
    if (!out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr || out->len == 0) return -1;
    char tmp[4096];
    if (!getcwd(tmp, sizeof(tmp))) return -1;
    size_t len = strlen(tmp);
    if (len > out->len) return -1;
    memcpy(out->ptr, tmp, len);
    return (int64_t)len;
}

int32_t jig_os_chdir(const void* path_sl) {
    char pbuf[4096];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    return chdir(pbuf) == 0 ? 0 : -1;
}

int32_t jig_os_setenv(const void* key_sl, const void* val_sl) {
    char kbuf[512], vbuf[4096];
    if (!jig_os_copy_cstr(key_sl, kbuf, sizeof(kbuf))) return -1;
    if (!jig_os_copy_cstr(val_sl, vbuf, sizeof(vbuf))) return -1;
    return setenv(kbuf, vbuf, 1) == 0 ? 0 : -1;
}

int32_t jig_os_unsetenv(const void* key_sl) {
    char kbuf[512];
    if (!jig_os_copy_cstr(key_sl, kbuf, sizeof(kbuf))) return -1;
    return unsetenv(kbuf) == 0 ? 0 : -1;
}

int32_t jig_os_fs_rename(const void* old_sl, const void* new_sl) {
    char obuf[4096], nbuf[4096];
    if (!jig_os_copy_cstr(old_sl, obuf, sizeof(obuf))) return -1;
    if (!jig_os_copy_cstr(new_sl, nbuf, sizeof(nbuf))) return -1;
    return rename(obuf, nbuf) == 0 ? 0 : -1;
}

int32_t jig_os_fs_rmdir(const void* path_sl) {
    char pbuf[4096];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    return rmdir(pbuf) == 0 ? 0 : -1;
}

bool jig_os_isatty(int32_t fd) {
    return isatty(fd) != 0;
}

int64_t jig_os_cpu_count(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (int64_t)n : 1;
}

void jig_os_thread_yield(void) {
    sched_yield();
}

typedef struct {
    pthread_rwlock_t lock;
    int64_t value;
} JigRwLockI64;

uint64_t jig_os_rwlock_create(int64_t initial) {
    JigRwLockI64* rw = (JigRwLockI64*)calloc(1, sizeof(JigRwLockI64));
    if (!rw) return 0;
    pthread_rwlock_init(&rw->lock, NULL);
    rw->value = initial;
    return (uint64_t)(uintptr_t)rw;
}

int64_t jig_os_rwlock_read(uint64_t handle) {
    JigRwLockI64* rw = (JigRwLockI64*)(uintptr_t)handle;
    if (!rw) return 0;
    pthread_rwlock_rdlock(&rw->lock);
    int64_t v = rw->value;
    pthread_rwlock_unlock(&rw->lock);
    return v;
}

void jig_os_rwlock_write(uint64_t handle, int64_t val) {
    JigRwLockI64* rw = (JigRwLockI64*)(uintptr_t)handle;
    if (!rw) return;
    pthread_rwlock_wrlock(&rw->lock);
    rw->value = val;
    pthread_rwlock_unlock(&rw->lock);
}

void jig_os_rwlock_destroy(uint64_t handle) {
    JigRwLockI64* rw = (JigRwLockI64*)(uintptr_t)handle;
    if (!rw) return;
    pthread_rwlock_destroy(&rw->lock);
    free(rw);
}

int32_t jig_os_tcp_connect(const void* host_sl, int32_t port) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    char pbuf[16];
    snprintf(pbuf, sizeof(pbuf), "%d", port);
    struct addrinfo hints, *res = NULL, *p = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, pbuf, &hints, &res) != 0) return -1;
    int fd = -1;
    for (p = res; p != NULL; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        if (connect(fd, p->ai_addr, p->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

int64_t jig_os_dns_resolve_v4(const void* host_sl) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, NULL, &hints, &res) != 0 || !res) return -1;
    struct sockaddr_in* sin = (struct sockaddr_in*)res->ai_addr;
    uint32_t ip = ntohl(sin->sin_addr.s_addr);
    freeaddrinfo(res);
    return (int64_t)ip;
}

/* ==================== Wave 30 (Phase 9): Non-blocking IO, Wakeup & TLS 1.2/1.3 ==================== */

int64_t jig_os_fd_read_nb(int32_t fd, const void* buf_sl) {
    const JigSliceU8* sl = (const JigSliceU8*)buf_sl;
    if (!sl || fd < 0) return -1;
    if (sl->len == 0) return 0;
    ssize_t n;
    do {
        n = read(fd, sl->ptr, sl->len);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
    return (int64_t)n;
}

int64_t jig_os_fd_write_nb(int32_t fd, const void* buf_sl) {
    const JigConstSliceU8* sl = (const JigConstSliceU8*)buf_sl;
    if (!sl || fd < 0) return -1;
    if (sl->len == 0) return 0;
    ssize_t n;
    do {
        n = write(fd, sl->ptr, sl->len);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
    return (int64_t)n;
}

int32_t jig_os_tcp_connect_nb(const void* host_sl, int32_t port) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    char pbuf[16];
    snprintf(pbuf, sizeof(pbuf), "%d", port);
    struct addrinfo hints, *res = NULL, *p = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, pbuf, &hints, &res) != 0) return -1;
    int fd = -1;
    for (p = res; p != NULL; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int rc = connect(fd, p->ai_addr, p->ai_addrlen);
        if (rc == 0 || (rc < 0 && errno == EINPROGRESS)) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

int32_t jig_os_tcp_connect_check(int32_t fd) {
    if (fd < 0) return -1;
    int err = 0;
    socklen_t len = sizeof(err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0) return -1;
    return err == 0 ? 0 : -1;
}

int32_t jig_os_wakeup_create(void) {
#ifdef __linux__
    return eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
#else
    return -1;
#endif
}

int32_t jig_os_wakeup_signal(int32_t wfd) {
    if (wfd < 0) return -1;
    uint64_t one = 1;
    ssize_t n = write(wfd, &one, sizeof(one));
    if (n == (ssize_t)sizeof(one)) return 0;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
}

int32_t jig_os_wakeup_drain(int32_t wfd) {
    if (wfd < 0) return -1;
    uint64_t val = 0;
    ssize_t n = read(wfd, &val, sizeof(val));
    if (n == (ssize_t)sizeof(val)) return 0;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
}

void jig_os_wakeup_close(int32_t wfd) {
    if (wfd >= 0) close(wfd);
}

/* Dynamic OpenSSL 3.x / 1.1.x TLS 1.2/1.3 Loader (zero mandatory link dependency) */
typedef void* (*jig_ssl_method_fn)(void);
typedef void* (*jig_ssl_ctx_new_fn)(const void*);
typedef void  (*jig_ssl_ctx_free_fn)(void*);
typedef int   (*jig_ssl_ctx_def_verify_fn)(void*);
typedef void  (*jig_ssl_ctx_set_verify_fn)(void*, int, void*);
typedef int   (*jig_ssl_ctx_use_file_fn)(void*, const char*, int);
typedef void* (*jig_ssl_new_fn)(void*);
typedef void  (*jig_ssl_free_fn)(void*);
typedef int   (*jig_ssl_set_fd_fn)(void*, int);
typedef long  (*jig_ssl_ctrl_fn)(void*, int, long, void*);
typedef int   (*jig_ssl_set1_host_fn)(void*, const char*);
typedef int   (*jig_ssl_handshake_fn)(void*);
typedef int   (*jig_ssl_rw_fn)(void*, void*, int);
typedef int   (*jig_ssl_write_fn)(void*, const void*, int);
typedef int   (*jig_ssl_shutdown_fn)(void*);

typedef struct {
    int ready;
    void* lib;
    jig_ssl_method_fn client_method;
    jig_ssl_method_fn server_method;
    jig_ssl_ctx_new_fn ctx_new;
    jig_ssl_ctx_free_fn ctx_free;
    jig_ssl_ctx_def_verify_fn ctx_set_default_verify_paths;
    jig_ssl_ctx_set_verify_fn ctx_set_verify;
    jig_ssl_ctx_use_file_fn ctx_use_cert_file;
    jig_ssl_ctx_use_file_fn ctx_use_key_file;
    jig_ssl_new_fn ssl_new;
    jig_ssl_free_fn ssl_free;
    jig_ssl_set_fd_fn ssl_set_fd;
    jig_ssl_ctrl_fn ssl_ctrl;
    jig_ssl_set1_host_fn ssl_set1_host;
    jig_ssl_handshake_fn ssl_connect;
    jig_ssl_handshake_fn ssl_accept;
    jig_ssl_rw_fn ssl_read;
    jig_ssl_write_fn ssl_write;
    jig_ssl_shutdown_fn ssl_shutdown;
} JigSslApi;

static JigSslApi g_ssl_api;
static pthread_once_t g_ssl_once = PTHREAD_ONCE_INIT;

static void jig_ssl_init_once(void) {
    memset(&g_ssl_api, 0, sizeof(g_ssl_api));
    void* h = dlopen("libssl.so.3", RTLD_LAZY | RTLD_LOCAL);
    if (!h) h = dlopen("libssl.so.1.1", RTLD_LAZY | RTLD_LOCAL);
    if (!h) h = dlopen("libssl.so", RTLD_LAZY | RTLD_LOCAL);
    if (!h) return;
    g_ssl_api.lib = h;
    g_ssl_api.client_method = (jig_ssl_method_fn)dlsym(h, "TLS_client_method");
    g_ssl_api.server_method = (jig_ssl_method_fn)dlsym(h, "TLS_server_method");
    g_ssl_api.ctx_new = (jig_ssl_ctx_new_fn)dlsym(h, "SSL_CTX_new");
    g_ssl_api.ctx_free = (jig_ssl_ctx_free_fn)dlsym(h, "SSL_CTX_free");
    g_ssl_api.ctx_set_default_verify_paths = (jig_ssl_ctx_def_verify_fn)dlsym(h, "SSL_CTX_set_default_verify_paths");
    g_ssl_api.ctx_set_verify = (jig_ssl_ctx_set_verify_fn)dlsym(h, "SSL_CTX_set_verify");
    g_ssl_api.ctx_use_cert_file = (jig_ssl_ctx_use_file_fn)dlsym(h, "SSL_CTX_use_certificate_file");
    g_ssl_api.ctx_use_key_file = (jig_ssl_ctx_use_file_fn)dlsym(h, "SSL_CTX_use_PrivateKey_file");
    g_ssl_api.ssl_new = (jig_ssl_new_fn)dlsym(h, "SSL_new");
    g_ssl_api.ssl_free = (jig_ssl_free_fn)dlsym(h, "SSL_free");
    g_ssl_api.ssl_set_fd = (jig_ssl_set_fd_fn)dlsym(h, "SSL_set_fd");
    g_ssl_api.ssl_ctrl = (jig_ssl_ctrl_fn)dlsym(h, "SSL_ctrl");
    g_ssl_api.ssl_set1_host = (jig_ssl_set1_host_fn)dlsym(h, "SSL_set1_host");
    g_ssl_api.ssl_connect = (jig_ssl_handshake_fn)dlsym(h, "SSL_connect");
    g_ssl_api.ssl_accept = (jig_ssl_handshake_fn)dlsym(h, "SSL_accept");
    g_ssl_api.ssl_read = (jig_ssl_rw_fn)dlsym(h, "SSL_read");
    g_ssl_api.ssl_write = (jig_ssl_write_fn)dlsym(h, "SSL_write");
    g_ssl_api.ssl_shutdown = (jig_ssl_shutdown_fn)dlsym(h, "SSL_shutdown");
    if (g_ssl_api.client_method && g_ssl_api.server_method && g_ssl_api.ctx_new &&
        g_ssl_api.ctx_free && g_ssl_api.ssl_new && g_ssl_api.ssl_free &&
        g_ssl_api.ssl_set_fd && g_ssl_api.ssl_connect && g_ssl_api.ssl_accept &&
        g_ssl_api.ssl_read && g_ssl_api.ssl_write && g_ssl_api.ssl_shutdown) {
        g_ssl_api.ready = 1;
    }
}

typedef struct {
    void* ssl;
    void* owned_ctx;
    int32_t fd;
} JigTlsConn;

int32_t jig_os_tls_available(void) {
    pthread_once(&g_ssl_once, jig_ssl_init_once);
    return g_ssl_api.ready;
}

int64_t jig_os_tls_connect(const void* host_sl, int32_t port, bool verify_peer) {
    if (!jig_os_tls_available()) return 0;
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return 0;
    int fd = jig_os_tcp_connect(host_sl, port);
    if (fd < 0) return 0;
    void* ctx = g_ssl_api.ctx_new(g_ssl_api.client_method());
    if (!ctx) { close(fd); return 0; }
    if (verify_peer) {
        if (g_ssl_api.ctx_set_default_verify_paths) g_ssl_api.ctx_set_default_verify_paths(ctx);
        if (g_ssl_api.ctx_set_verify) g_ssl_api.ctx_set_verify(ctx, 1 /* SSL_VERIFY_PEER */, NULL);
    } else {
        if (g_ssl_api.ctx_set_verify) g_ssl_api.ctx_set_verify(ctx, 0 /* SSL_VERIFY_NONE */, NULL);
    }
    void* ssl = g_ssl_api.ssl_new(ctx);
    if (!ssl) { g_ssl_api.ctx_free(ctx); close(fd); return 0; }
    /* SNI: SSL_CTRL_SET_TLSEXT_HOSTNAME = 55, TLSEXT_NAMETYPE_host_name = 0 */
    if (g_ssl_api.ssl_ctrl) g_ssl_api.ssl_ctrl(ssl, 55, 0, hbuf);
    if (verify_peer && g_ssl_api.ssl_set1_host) g_ssl_api.ssl_set1_host(ssl, hbuf);
    g_ssl_api.ssl_set_fd(ssl, fd);
    if (g_ssl_api.ssl_connect(ssl) != 1) {
        g_ssl_api.ssl_free(ssl);
        g_ssl_api.ctx_free(ctx);
        close(fd);
        return 0;
    }
    JigTlsConn* conn = (JigTlsConn*)malloc(sizeof(JigTlsConn));
    if (!conn) {
        g_ssl_api.ssl_shutdown(ssl);
        g_ssl_api.ssl_free(ssl);
        g_ssl_api.ctx_free(ctx);
        close(fd);
        return 0;
    }
    conn->ssl = ssl;
    conn->owned_ctx = ctx;
    conn->fd = fd;
    return (int64_t)(uintptr_t)conn;
}

int64_t jig_os_tls_server_ctx_create(const void* cert_path_sl, const void* key_path_sl) {
    if (!jig_os_tls_available()) return 0;
    char cbuf[1024], kbuf[1024];
    if (!jig_os_copy_cstr(cert_path_sl, cbuf, sizeof(cbuf))) return 0;
    if (!jig_os_copy_cstr(key_path_sl, kbuf, sizeof(kbuf))) return 0;
    void* ctx = g_ssl_api.ctx_new(g_ssl_api.server_method());
    if (!ctx) return 0;
    /* SSL_FILETYPE_PEM = 1 */
    if (!g_ssl_api.ctx_use_cert_file || g_ssl_api.ctx_use_cert_file(ctx, cbuf, 1) != 1) {
        g_ssl_api.ctx_free(ctx);
        return 0;
    }
    if (!g_ssl_api.ctx_use_key_file || g_ssl_api.ctx_use_key_file(ctx, kbuf, 1) != 1) {
        g_ssl_api.ctx_free(ctx);
        return 0;
    }
    return (int64_t)(uintptr_t)ctx;
}

void jig_os_tls_server_ctx_destroy(int64_t ctx_handle) {
    if (!ctx_handle || !jig_os_tls_available()) return;
    g_ssl_api.ctx_free((void*)(uintptr_t)ctx_handle);
}

int64_t jig_os_tls_accept_fd(int64_t ctx_handle, int32_t client_fd) {
    if (!ctx_handle || client_fd < 0 || !jig_os_tls_available()) {
        if (client_fd >= 0) close(client_fd);
        return 0;
    }
    void* ctx = (void*)(uintptr_t)ctx_handle;
    void* ssl = g_ssl_api.ssl_new(ctx);
    if (!ssl) { close(client_fd); return 0; }
    g_ssl_api.ssl_set_fd(ssl, client_fd);
    if (g_ssl_api.ssl_accept(ssl) != 1) {
        g_ssl_api.ssl_free(ssl);
        close(client_fd);
        return 0;
    }
    JigTlsConn* conn = (JigTlsConn*)malloc(sizeof(JigTlsConn));
    if (!conn) {
        g_ssl_api.ssl_shutdown(ssl);
        g_ssl_api.ssl_free(ssl);
        close(client_fd);
        return 0;
    }
    conn->ssl = ssl;
    conn->owned_ctx = NULL;
    conn->fd = client_fd;
    return (int64_t)(uintptr_t)conn;
}

int64_t jig_os_tls_read(int64_t conn_handle, const void* buf_sl) {
    if (!conn_handle || !buf_sl || !jig_os_tls_available()) return -1;
    JigTlsConn* conn = (JigTlsConn*)(uintptr_t)conn_handle;
    const JigSliceU8* sl = (const JigSliceU8*)buf_sl;
    if (sl->len == 0) return 0;
    int cap = sl->len > 1073741824 ? 1073741824 : (int)sl->len;
    int n = g_ssl_api.ssl_read(conn->ssl, sl->ptr, cap);
    return n < 0 ? -1 : (int64_t)n;
}

int64_t jig_os_tls_write(int64_t conn_handle, const void* buf_sl) {
    if (!conn_handle || !buf_sl || !jig_os_tls_available()) return -1;
    JigTlsConn* conn = (JigTlsConn*)(uintptr_t)conn_handle;
    const JigConstSliceU8* sl = (const JigConstSliceU8*)buf_sl;
    if (sl->len == 0) return 0;
    int cap = sl->len > 1073741824 ? 1073741824 : (int)sl->len;
    int n = g_ssl_api.ssl_write(conn->ssl, sl->ptr, cap);
    return n < 0 ? -1 : (int64_t)n;
}

void jig_os_tls_close(int64_t conn_handle) {
    if (!conn_handle || !jig_os_tls_available()) return;
    JigTlsConn* conn = (JigTlsConn*)(uintptr_t)conn_handle;
    if (conn->ssl) {
        g_ssl_api.ssl_shutdown(conn->ssl);
        g_ssl_api.ssl_free(conn->ssl);
    }
    if (conn->owned_ctx) {
        g_ssl_api.ctx_free(conn->owned_ctx);
    }
    if (conn->fd >= 0) close(conn->fd);
    free(conn);
}

#endif


/* =========================================================================
 * Windows Native Runtime (Win32 / Winsock2 / WSAPoll / SRWLOCK / BCrypt / TLS)
 * ========================================================================= */
#if defined(_WIN32) && !defined(JIG_FREESTANDING)
#ifndef SECURITY_WIN32
#define SECURITY_WIN32
#endif
#include <security.h>
#include <schannel.h>

typedef struct {
    const JigConstSliceU8* ptr;
    size_t len;
} JigSliceOfSlices;

typedef struct {
    int32_t* ptr;
    size_t len;
} JigSliceI32;

/* ---- Winsock2 one-time initialization & 64-bit safe SOCKET <-> int32_t table ---- */
#define JIG_WIN_SOCK_BASE 10000
#define JIG_WIN_MAX_SOCKS 4096

static INIT_ONCE g_jig_wsa_once = INIT_ONCE_STATIC_INIT;
static SRWLOCK g_jig_sock_lock = SRWLOCK_INIT;
static SOCKET g_jig_socks[JIG_WIN_MAX_SOCKS];
static uint8_t g_jig_sock_used[JIG_WIN_MAX_SOCKS];

static BOOL CALLBACK jig_win_wsa_init_cb(PINIT_ONCE once, PVOID param, PVOID* ctx) {
    (void)once; (void)param; (void)ctx;
    WSADATA wsa;
    (void)WSAStartup(MAKEWORD(2, 2), &wsa);
    for (int i = 0; i < JIG_WIN_MAX_SOCKS; i++) {
        g_jig_socks[i] = INVALID_SOCKET;
        g_jig_sock_used[i] = 0;
    }
    return TRUE;
}

static void jig_win_wsa_init(void) {
    InitOnceExecuteOnce(&g_jig_wsa_once, jig_win_wsa_init_cb, NULL, NULL);
}

static int32_t jig_win_sock_alloc(SOCKET s) {
    if (s == INVALID_SOCKET) return -1;
    jig_win_wsa_init();
    AcquireSRWLockExclusive(&g_jig_sock_lock);
    for (int i = 0; i < JIG_WIN_MAX_SOCKS; i++) {
        if (!g_jig_sock_used[i]) {
            g_jig_sock_used[i] = 1;
            g_jig_socks[i] = s;
            ReleaseSRWLockExclusive(&g_jig_sock_lock);
            return JIG_WIN_SOCK_BASE + i;
        }
    }
    ReleaseSRWLockExclusive(&g_jig_sock_lock);
    closesocket(s);
    return -1;
}

static SOCKET jig_win_sock_get(int32_t fd) {
    if (fd < JIG_WIN_SOCK_BASE || fd >= JIG_WIN_SOCK_BASE + JIG_WIN_MAX_SOCKS) {
        return INVALID_SOCKET;
    }
    int idx = fd - JIG_WIN_SOCK_BASE;
    AcquireSRWLockShared(&g_jig_sock_lock);
    SOCKET s = g_jig_sock_used[idx] ? g_jig_socks[idx] : INVALID_SOCKET;
    ReleaseSRWLockShared(&g_jig_sock_lock);
    return s;
}

static void jig_win_sock_free(int32_t fd) {
    if (fd < JIG_WIN_SOCK_BASE || fd >= JIG_WIN_SOCK_BASE + JIG_WIN_MAX_SOCKS) return;
    int idx = fd - JIG_WIN_SOCK_BASE;
    SOCKET s = INVALID_SOCKET;
    AcquireSRWLockExclusive(&g_jig_sock_lock);
    if (g_jig_sock_used[idx]) {
        s = g_jig_socks[idx];
        g_jig_socks[idx] = INVALID_SOCKET;
        g_jig_sock_used[idx] = 0;
    }
    ReleaseSRWLockExclusive(&g_jig_sock_lock);
    if (s != INVALID_SOCKET) closesocket(s);
}

/* ---- Pure C11 heap/buffer helpers ---- */
void jig_os_stdout_flush(void) { fflush(stdout); }

size_t jig_os_raw_alloc(size_t n) {
    void* p = calloc(n ? n : 1, 1);
    return (size_t)(uintptr_t)p;
}
size_t jig_os_raw_realloc(size_t p, size_t n) {
    void* np = realloc((void*)(uintptr_t)p, n ? n : 1);
    return (size_t)(uintptr_t)np;
}
void jig_os_raw_free(size_t p) { if (p != 0) free((void*)(uintptr_t)p); }
uint8_t jig_os_raw_load_u8(size_t p, size_t idx) { return ((const uint8_t*)(uintptr_t)p)[idx]; }
void jig_os_raw_store_u8(size_t p, size_t idx, uint8_t v) { ((uint8_t*)(uintptr_t)p)[idx] = v; }
int64_t jig_os_raw_load_i64(size_t p, size_t idx) { return ((const int64_t*)(uintptr_t)p)[idx]; }
void jig_os_raw_store_i64(size_t p, size_t idx, int64_t v) { ((int64_t*)(uintptr_t)p)[idx] = v; }
uint64_t jig_os_raw_load_u64(size_t p, size_t idx) { return ((const uint64_t*)(uintptr_t)p)[idx]; }
void jig_os_raw_store_u64(size_t p, size_t idx, uint64_t v) { ((uint64_t*)(uintptr_t)p)[idx] = v; }
void jig_os_raw_memmove(size_t dst, size_t dst_off, size_t src, size_t src_off, size_t len) {
    if (len == 0) return;
    memmove(((uint8_t*)(uintptr_t)dst) + dst_off, ((const uint8_t*)(uintptr_t)src) + src_off, len);
}
void jig_os_raw_copy_from_slice(size_t dst, size_t dst_off, const void* src_sl) {
    if (!src_sl) return;
    const JigConstSliceU8* s = (const JigConstSliceU8*)src_sl;
    if (!s->ptr || s->len == 0) return;
    memcpy(((uint8_t*)(uintptr_t)dst) + dst_off, s->ptr, s->len);
}

int64_t jig_os_buf_init(const void* vp, size_t cap) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return 1;
    v->ptr_id = 0; v->len = 0; v->cap = 0;
    if (cap == 0) return 0;
    uint8_t* p = (uint8_t*)malloc(cap);
    if (!p) return 1;
    v->ptr_id = (size_t)(uintptr_t)p;
    v->cap = cap;
    return 0;
}
int64_t jig_os_buf_push(const void* vp, uint8_t b) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return 1;
    if (v->len == v->cap) {
        size_t ncap = (v->cap == 0) ? 8 : (v->cap * 2);
        uint8_t* np = (uint8_t*)realloc((void*)(uintptr_t)v->ptr_id, ncap);
        if (!np) return 1;
        v->ptr_id = (size_t)(uintptr_t)np;
        v->cap = ncap;
    }
    ((uint8_t*)(uintptr_t)v->ptr_id)[v->len] = b;
    v->len += 1;
    return 0;
}
uint8_t jig_os_buf_get(const void* vp, size_t idx) {
    const JigVecHdr* v = (const JigVecHdr*)vp;
    if (!v || v->ptr_id == 0 || idx >= v->len) abort();
    return ((const uint8_t*)(uintptr_t)v->ptr_id)[idx];
}
void jig_os_buf_set(const void* vp, size_t idx, uint8_t val) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v || v->ptr_id == 0 || idx >= v->len) abort();
    ((uint8_t*)(uintptr_t)v->ptr_id)[idx] = val;
}
void jig_os_buf_deinit(const void* vp) {
    JigVecHdr* v = (JigVecHdr*)vp;
    if (!v) return;
    if (v->ptr_id != 0) {
        free((void*)(uintptr_t)v->ptr_id);
        v->ptr_id = 0;
    }
    v->len = 0;
    v->cap = 0;
}

/* ---- File System & Directories ---- */
static int32_t jig_win_errno_to_fs_err(int e) {
    if (e == ENOENT) return -1;
    if (e == EACCES || e == EPERM) return -2;
    if (e == EEXIST) return -3;
    if (e == EINVAL || e == ENAMETOOLONG) return -6;
    return -4;
}

int32_t jig_os_fs_open(const void* path_sl, int32_t mode) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    int flags = _O_RDONLY | _O_BINARY;
    if (mode == 1) flags = _O_WRONLY | _O_CREAT | _O_TRUNC | _O_BINARY;
    else if (mode == 2) flags = _O_WRONLY | _O_CREAT | _O_APPEND | _O_BINARY;
    else if (mode == 3) flags = _O_RDWR | _O_CREAT | _O_BINARY;
    int fd = _open(path, flags, _S_IREAD | _S_IWRITE);
    if (fd < 0) return jig_win_errno_to_fs_err(errno);
    return (int32_t)fd;
}

int64_t jig_os_fs_read(int32_t fd, const void* buf_sl) {
    if (fd < 0 || !buf_sl) return -5;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    if (out->len == 0) return 0;
    if (!out->ptr) return -4;
    unsigned int req = (out->len > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)out->len;
    int n = _read(fd, out->ptr, req);
    return (n < 0) ? -4 : (int64_t)n;
}

int64_t jig_os_fs_write_all(int32_t fd, const void* data_sl) {
    if (fd < 0 || !data_sl) return -5;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (d->len == 0) return 0;
    if (!d->ptr) return -4;
    size_t written = 0;
    while (written < d->len) {
        size_t rem = d->len - written;
        unsigned int chunk = (rem > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)rem;
        int n = _write(fd, d->ptr + written, chunk);
        if (n <= 0) return -4;
        written += (size_t)n;
    }
    return 0;
}

int64_t jig_os_fs_seek(int32_t fd, int64_t offset, int32_t whence) {
    if (fd < 0) return -5;
    int w = SEEK_SET;
    if (whence == 1) w = SEEK_CUR;
    else if (whence == 2) w = SEEK_END;
    __int64 res = _lseeki64(fd, (__int64)offset, w);
    return (res < 0) ? -4 : (int64_t)res;
}

int64_t jig_os_fs_stat_size(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    struct _stat64 st;
    if (_stat64(path, &st) != 0) return (int64_t)jig_win_errno_to_fs_err(errno);
    return (int64_t)st.st_size;
}

int32_t jig_os_fs_stat_is_dir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    struct _stat64 st;
    if (_stat64(path, &st) != 0) return jig_win_errno_to_fs_err(errno);
    return (st.st_mode & _S_IFDIR) ? 1 : 0;
}

int32_t jig_os_fs_mkdir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    if (_mkdir(path) != 0) return jig_win_errno_to_fs_err(errno);
    return 0;
}

int32_t jig_os_fs_unlink(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return -6;
    if (_unlink(path) != 0) {
        if (_rmdir(path) == 0) return 0;
        return jig_win_errno_to_fs_err(errno);
    }
    return 0;
}

int32_t jig_os_fs_rename(const void* old_sl, const void* new_sl) {
    char obuf[4096], nbuf[4096];
    if (!jig_os_copy_cstr(old_sl, obuf, sizeof(obuf))) return -1;
    if (!jig_os_copy_cstr(new_sl, nbuf, sizeof(nbuf))) return -1;
    return MoveFileExA(obuf, nbuf, MOVEFILE_REPLACE_EXISTING) ? 0 : -1;
}

int32_t jig_os_fs_rmdir(const void* path_sl) {
    char pbuf[4096];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    return _rmdir(pbuf) == 0 ? 0 : -1;
}

typedef struct {
    HANDLE h;
    WIN32_FIND_DATAA fd;
    int has_pending;
} JigWinDir;

uint64_t jig_os_fs_open_dir(const void* path_sl) {
    char path[4096];
    if (!jig_os_copy_cstr(path_sl, path, sizeof(path))) return 0;
    size_t len = strlen(path);
    if (len + 3 >= sizeof(path)) return 0;
    if (len > 0 && path[len - 1] != '\\' && path[len - 1] != '/') {
        path[len++] = '\\';
    }
    path[len++] = '*';
    path[len] = '\0';
    JigWinDir* d = (JigWinDir*)calloc(1, sizeof(JigWinDir));
    if (!d) return 0;
    d->h = FindFirstFileA(path, &d->fd);
    if (d->h == INVALID_HANDLE_VALUE) {
        free(d);
        return 0;
    }
    d->has_pending = 1;
    return (uint64_t)(uintptr_t)d;
}

int64_t jig_os_fs_next_dir_into(uint64_t handle, const void* out_sl) {
    if (handle == 0 || !out_sl) return -5;
    JigWinDir* d = (JigWinDir*)(uintptr_t)handle;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    for (;;) {
        if (!d->has_pending) {
            if (!FindNextFileA(d->h, &d->fd)) {
                DWORD err = GetLastError();
                return (err == ERROR_NO_MORE_FILES) ? 0 : -4;
            }
        } else {
            d->has_pending = 0;
        }
        if (strcmp(d->fd.cFileName, ".") == 0 || strcmp(d->fd.cFileName, "..") == 0) continue;
        size_t n = strlen(d->fd.cFileName);
        if (n > out->len) n = out->len;
        if (n > 0 && out->ptr) memcpy(out->ptr, d->fd.cFileName, n);
        return (int64_t)n;
    }
}

void jig_os_fs_close(int32_t fd) { if (fd >= 0) _close(fd); }

void jig_os_fs_dir_close(uint64_t handle) {
    if (handle != 0) {
        JigWinDir* d = (JigWinDir*)(uintptr_t)handle;
        if (d->h != INVALID_HANDLE_VALUE) FindClose(d->h);
        free(d);
    }
}

/* ---- Subprocess (CreateProcessA + anonymous pipes) ---- */
#define JIG_WIN_MAX_PROCS 256
static SRWLOCK g_jig_proc_lock = SRWLOCK_INIT;
static HANDLE g_jig_procs[JIG_WIN_MAX_PROCS];

static int32_t jig_win_proc_store(HANDLE h) {
    AcquireSRWLockExclusive(&g_jig_proc_lock);
    for (int i = 1; i < JIG_WIN_MAX_PROCS; i++) {
        if (g_jig_procs[i] == NULL) {
            g_jig_procs[i] = h;
            ReleaseSRWLockExclusive(&g_jig_proc_lock);
            return (int32_t)i;
        }
    }
    ReleaseSRWLockExclusive(&g_jig_proc_lock);
    return -1;
}

static HANDLE jig_win_proc_take(int32_t pid) {
    if (pid <= 0 || pid >= JIG_WIN_MAX_PROCS) return NULL;
    AcquireSRWLockExclusive(&g_jig_proc_lock);
    HANDLE h = g_jig_procs[pid];
    g_jig_procs[pid] = NULL;
    ReleaseSRWLockExclusive(&g_jig_proc_lock);
    return h;
}

static int32_t jig_os_proc_spawn_cargv(char* const* cargv, const void* out_fds_sl) {
    if (!cargv || !cargv[0] || !out_fds_sl) return -1;
    const JigSliceI32* out = (const JigSliceI32*)out_fds_sl;
    if (!out->ptr || out->len < 4) return -1;

    char cmdline[16384];
    size_t pos = 0;
    for (int i = 0; cargv[i] != NULL; i++) {
        if (i > 0) {
            if (pos + 1 >= sizeof(cmdline)) return -1;
            cmdline[pos++] = ' ';
        }
        const char* a = cargv[i];
        int need_q = (a[0] == '\0') || (strchr(a, ' ') != NULL) || (strchr(a, '\t') != NULL);
        if (need_q) {
            if (pos + 1 >= sizeof(cmdline)) return -1;
            cmdline[pos++] = '"';
        }
        for (size_t j = 0; a[j] != '\0'; j++) {
            if (a[j] == '"') {
                if (pos + 2 >= sizeof(cmdline)) return -1;
                cmdline[pos++] = '\\';
                cmdline[pos++] = '"';
            } else {
                if (pos + 1 >= sizeof(cmdline)) return -1;
                cmdline[pos++] = a[j];
            }
        }
        if (need_q) {
            if (pos + 1 >= sizeof(cmdline)) return -1;
            cmdline[pos++] = '"';
        }
    }
    cmdline[pos] = '\0';

    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    HANDLE in_r = NULL, in_w = NULL, out_r = NULL, out_w = NULL, err_r = NULL, err_w = NULL;
    if (!CreatePipe(&in_r, &in_w, &sa, 0)) return -2;
    if (!CreatePipe(&out_r, &out_w, &sa, 0)) { CloseHandle(in_r); CloseHandle(in_w); return -2; }
    if (!CreatePipe(&err_r, &err_w, &sa, 0)) {
        CloseHandle(in_r); CloseHandle(in_w); CloseHandle(out_r); CloseHandle(out_w);
        return -2;
    }
    SetHandleInformation(in_w, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(err_r, HANDLE_FLAG_INHERIT, 0);

    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = in_r;
    si.hStdOutput = out_w;
    si.hStdError = err_w;

    BOOL ok = CreateProcessA(NULL, cmdline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi);
    CloseHandle(in_r);
    CloseHandle(out_w);
    CloseHandle(err_w);
    if (!ok) {
        CloseHandle(in_w); CloseHandle(out_r); CloseHandle(err_r);
        return -1;
    }
    CloseHandle(pi.hThread);
    int32_t slot = jig_win_proc_store(pi.hProcess);
    if (slot < 0) {
        TerminateProcess(pi.hProcess, 1);
        CloseHandle(pi.hProcess);
        CloseHandle(in_w); CloseHandle(out_r); CloseHandle(err_r);
        return -1;
    }
    out->ptr[0] = slot;
    out->ptr[1] = (int32_t)_open_osfhandle((intptr_t)in_w, _O_WRONLY | _O_BINARY);
    out->ptr[2] = (int32_t)_open_osfhandle((intptr_t)out_r, _O_RDONLY | _O_BINARY);
    out->ptr[3] = (int32_t)_open_osfhandle((intptr_t)err_r, _O_RDONLY | _O_BINARY);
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
    char p0[4096], p1[4096];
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
        size_t rem = d->len - written;
        unsigned int chunk = (rem > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)rem;
        int n = _write(fd, d->ptr + written, chunk);
        if (n < 0) return -3;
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
    unsigned int req = (out->len > 0x7FFFFFFFu) ? 0x7FFFFFFFu : (unsigned int)out->len;
    int n = _read(fd, out->ptr, req);
    return (n < 0) ? -4 : (int64_t)n;
}

void jig_os_proc_close_fd(int32_t fd) { if (fd >= 0) _close(fd); }

int32_t jig_os_proc_wait(int32_t pid, int32_t stdin_fd, int32_t stdout_fd, int32_t stderr_fd) {
    if (stdin_fd >= 0) _close(stdin_fd);
    if (stdout_fd >= 0) _close(stdout_fd);
    if (stderr_fd >= 0) _close(stderr_fd);
    HANDLE h = jig_win_proc_take(pid);
    if (!h) return -5;
    WaitForSingleObject(h, INFINITE);
    DWORD code = 0;
    BOOL ok = GetExitCodeProcess(h, &code);
    CloseHandle(h);
    return ok ? (int32_t)code : -5;
}

void jig_os_proc_kill_and_wait(int32_t pid, int32_t stdin_fd, int32_t stdout_fd, int32_t stderr_fd) {
    if (stdin_fd >= 0) _close(stdin_fd);
    if (stdout_fd >= 0) _close(stdout_fd);
    if (stderr_fd >= 0) _close(stderr_fd);
    HANDLE h = jig_win_proc_take(pid);
    if (!h) return;
    TerminateProcess(h, 1);
    WaitForSingleObject(h, INFINITE);
    CloseHandle(h);
}

/* ---- Threads, Mutex (SRWLOCK), RWLock (SRWLOCK), MPMC Channel (CONDITION_VARIABLE) ---- */
typedef struct {
    HANDLE th;
    int32_t arity;
    void* fn_ptr;
    int64_t a0;
    int64_t a1;
    int64_t a2;
    int64_t result;
} JigWinThreadState;

static DWORD WINAPI jig_win_thread_trampoline(LPVOID raw) {
    JigWinThreadState* st = (JigWinThreadState*)raw;
    if (st->arity == 1) {
        int64_t (*fn1)(int64_t) = (int64_t (*)(int64_t))st->fn_ptr;
        st->result = fn1(st->a0);
    } else if (st->arity == 2) {
        int64_t (*fn2)(int64_t, int64_t) = (int64_t (*)(int64_t, int64_t))st->fn_ptr;
        st->result = fn2(st->a0, st->a1);
    } else {
        int64_t (*fn3)(int64_t, int64_t, int64_t) = (int64_t (*)(int64_t, int64_t, int64_t))st->fn_ptr;
        st->result = fn3(st->a0, st->a1, st->a2);
    }
    return 0;
}

uint64_t jig_os_thread_spawn1(uint64_t fn_addr, int64_t a0) {
    if (fn_addr == 0) return 0;
    JigWinThreadState* st = (JigWinThreadState*)calloc(1, sizeof(JigWinThreadState));
    if (!st) return 0;
    st->arity = 1; st->fn_ptr = (void*)(uintptr_t)fn_addr; st->a0 = a0;
    st->th = CreateThread(NULL, 0, jig_win_thread_trampoline, st, 0, NULL);
    if (!st->th) { free(st); return 0; }
    return (uint64_t)(uintptr_t)st;
}

uint64_t jig_os_thread_spawn2(uint64_t fn_addr, int64_t a0, int64_t a1) {
    if (fn_addr == 0) return 0;
    JigWinThreadState* st = (JigWinThreadState*)calloc(1, sizeof(JigWinThreadState));
    if (!st) return 0;
    st->arity = 2; st->fn_ptr = (void*)(uintptr_t)fn_addr; st->a0 = a0; st->a1 = a1;
    st->th = CreateThread(NULL, 0, jig_win_thread_trampoline, st, 0, NULL);
    if (!st->th) { free(st); return 0; }
    return (uint64_t)(uintptr_t)st;
}

uint64_t jig_os_thread_spawn3(uint64_t fn_addr, int64_t a0, int64_t a1, int64_t a2) {
    if (fn_addr == 0) return 0;
    JigWinThreadState* st = (JigWinThreadState*)calloc(1, sizeof(JigWinThreadState));
    if (!st) return 0;
    st->arity = 3; st->fn_ptr = (void*)(uintptr_t)fn_addr; st->a0 = a0; st->a1 = a1; st->a2 = a2;
    st->th = CreateThread(NULL, 0, jig_win_thread_trampoline, st, 0, NULL);
    if (!st->th) { free(st); return 0; }
    return (uint64_t)(uintptr_t)st;
}

int64_t jig_os_thread_join(uint64_t state_id) {
    if (state_id == 0) return 0;
    JigWinThreadState* st = (JigWinThreadState*)(uintptr_t)state_id;
    WaitForSingleObject(st->th, INFINITE);
    CloseHandle(st->th);
    int64_t res = st->result;
    free(st);
    return res;
}

void jig_os_thread_yield(void) { (void)SwitchToThread(); }

typedef struct {
    SRWLOCK mu;
    int64_t value;
} JigWinMutex;

uint64_t jig_os_mutex_create(int64_t init_val) {
    JigWinMutex* m = (JigWinMutex*)calloc(1, sizeof(JigWinMutex));
    if (!m) return 0;
    InitializeSRWLock(&m->mu);
    m->value = init_val;
    return (uint64_t)(uintptr_t)m;
}
int64_t jig_os_mutex_lock_get(uint64_t id) {
    if (id == 0) return 0;
    JigWinMutex* m = (JigWinMutex*)(uintptr_t)id;
    AcquireSRWLockExclusive(&m->mu);
    return m->value;
}
void jig_os_mutex_unlock_set(uint64_t id, int64_t val) {
    if (id == 0) return;
    JigWinMutex* m = (JigWinMutex*)(uintptr_t)id;
    m->value = val;
    ReleaseSRWLockExclusive(&m->mu);
}
void jig_os_mutex_destroy(uint64_t id) {
    if (id == 0) return;
    free((void*)(uintptr_t)id);
}

typedef struct {
    SRWLOCK lock;
    int64_t value;
} JigWinRwLockI64;

uint64_t jig_os_rwlock_create(int64_t initial) {
    JigWinRwLockI64* rw = (JigWinRwLockI64*)calloc(1, sizeof(JigWinRwLockI64));
    if (!rw) return 0;
    InitializeSRWLock(&rw->lock);
    rw->value = initial;
    return (uint64_t)(uintptr_t)rw;
}
int64_t jig_os_rwlock_read(uint64_t handle) {
    JigWinRwLockI64* rw = (JigWinRwLockI64*)(uintptr_t)handle;
    if (!rw) return 0;
    AcquireSRWLockShared(&rw->lock);
    int64_t v = rw->value;
    ReleaseSRWLockShared(&rw->lock);
    return v;
}
void jig_os_rwlock_write(uint64_t handle, int64_t val) {
    JigWinRwLockI64* rw = (JigWinRwLockI64*)(uintptr_t)handle;
    if (!rw) return;
    AcquireSRWLockExclusive(&rw->lock);
    rw->value = val;
    ReleaseSRWLockExclusive(&rw->lock);
}
void jig_os_rwlock_destroy(uint64_t handle) {
    if (handle != 0) free((void*)(uintptr_t)handle);
}

typedef struct {
    int64_t a;
    int64_t b;
    int64_t c;
} JigWinChanSlot;

typedef struct {
    SRWLOCK mu;
    CONDITION_VARIABLE not_empty;
    CONDITION_VARIABLE not_full;
    JigWinChanSlot* ring;
    size_t cap;
    size_t head;
    size_t tail;
    size_t count;
    int closed;
} JigWinChan;

uint64_t jig_os_chan_create(size_t cap) {
    if (cap == 0) cap = 1;
    JigWinChan* ch = (JigWinChan*)calloc(1, sizeof(JigWinChan));
    if (!ch) return 0;
    ch->ring = (JigWinChanSlot*)calloc(cap, sizeof(JigWinChanSlot));
    if (!ch->ring) { free(ch); return 0; }
    ch->cap = cap;
    InitializeSRWLock(&ch->mu);
    InitializeConditionVariable(&ch->not_empty);
    InitializeConditionVariable(&ch->not_full);
    return (uint64_t)(uintptr_t)ch;
}

int32_t jig_os_chan_send3(uint64_t ch_id, int64_t a, int64_t b, int64_t c) {
    if (ch_id == 0) return -1;
    JigWinChan* ch = (JigWinChan*)(uintptr_t)ch_id;
    AcquireSRWLockExclusive(&ch->mu);
    while (ch->count == ch->cap && !ch->closed) {
        SleepConditionVariableSRW(&ch->not_full, &ch->mu, INFINITE, 0);
    }
    if (ch->closed) {
        ReleaseSRWLockExclusive(&ch->mu);
        return -1;
    }
    ch->ring[ch->tail].a = a;
    ch->ring[ch->tail].b = b;
    ch->ring[ch->tail].c = c;
    ch->tail = (ch->tail + 1) % ch->cap;
    ch->count += 1;
    WakeConditionVariable(&ch->not_empty);
    ReleaseSRWLockExclusive(&ch->mu);
    return 0;
}

int32_t jig_os_chan_send_buf(uint64_t ch_id, const JigVecHdr* msg) {
    if (!msg) return -1;
    int32_t rc = jig_os_chan_send3(ch_id, (int64_t)msg->ptr_id, (int64_t)msg->len, (int64_t)msg->cap);
    if (rc != 0 && msg->ptr_id != 0) free((void*)msg->ptr_id);
    return rc;
}

int32_t jig_os_chan_recv3(uint64_t ch_id, const void* out_sl) {
    if (ch_id == 0 || !out_sl) return -1;
    struct { int64_t* ptr; size_t len; }* sl = (void*)out_sl;
    if (!sl->ptr || sl->len < 3) return -1;
    JigWinChan* ch = (JigWinChan*)(uintptr_t)ch_id;
    AcquireSRWLockExclusive(&ch->mu);
    while (ch->count == 0 && !ch->closed) {
        SleepConditionVariableSRW(&ch->not_empty, &ch->mu, INFINITE, 0);
    }
    if (ch->count == 0 && ch->closed) {
        ReleaseSRWLockExclusive(&ch->mu);
        return -1;
    }
    JigWinChanSlot item = ch->ring[ch->head];
    ch->head = (ch->head + 1) % ch->cap;
    ch->count -= 1;
    WakeConditionVariable(&ch->not_full);
    ReleaseSRWLockExclusive(&ch->mu);
    sl->ptr[0] = item.a; sl->ptr[1] = item.b; sl->ptr[2] = item.c;
    return 0;
}

int32_t jig_os_chan_try_recv3(uint64_t ch_id, const void* out_sl) {
    if (ch_id == 0 || !out_sl) return -1;
    struct { int64_t* ptr; size_t len; }* sl = (void*)out_sl;
    if (!sl->ptr || sl->len < 3) return -1;
    JigWinChan* ch = (JigWinChan*)(uintptr_t)ch_id;
    AcquireSRWLockExclusive(&ch->mu);
    if (ch->count == 0) {
        int cl = ch->closed;
        ReleaseSRWLockExclusive(&ch->mu);
        return cl ? -1 : 0;
    }
    JigWinChanSlot item = ch->ring[ch->head];
    ch->head = (ch->head + 1) % ch->cap;
    ch->count -= 1;
    WakeConditionVariable(&ch->not_full);
    ReleaseSRWLockExclusive(&ch->mu);
    sl->ptr[0] = item.a; sl->ptr[1] = item.b; sl->ptr[2] = item.c;
    return 1;
}

void jig_os_chan_close(uint64_t ch_id) {
    if (ch_id == 0) return;
    JigWinChan* ch = (JigWinChan*)(uintptr_t)ch_id;
    AcquireSRWLockExclusive(&ch->mu);
    ch->closed = 1;
    WakeAllConditionVariable(&ch->not_empty);
    WakeAllConditionVariable(&ch->not_full);
    ReleaseSRWLockExclusive(&ch->mu);
}

void jig_os_chan_destroy(uint64_t ch_id) {
    if (ch_id == 0) return;
    JigWinChan* ch = (JigWinChan*)(uintptr_t)ch_id;
    free(ch->ring);
    free(ch);
}

/* ---- Time, RNG, Env, System Info ---- */
int64_t jig_os_rand_bytes(const void* out_sl) {
    if (!out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr && out->len > 0) return -1;
    if (out->len == 0) return 0;
    NTSTATUS st = BCryptGenRandom(NULL, out->ptr, (ULONG)out->len, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    return (st == 0) ? (int64_t)out->len : -1;
}

int64_t jig_os_clock_wall_ns(void) {
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    ULARGE_INTEGER ui;
    ui.LowPart = ft.dwLowDateTime;
    ui.HighPart = ft.dwHighDateTime;
    const uint64_t EPOCH_DIFF_100NS = 116444736000000000ULL;
    if (ui.QuadPart < EPOCH_DIFF_100NS) return 0;
    return (int64_t)((ui.QuadPart - EPOCH_DIFF_100NS) * 100ULL);
}

void jig_os_sleep_ms(int64_t ms) {
    if (ms <= 0) return;
    Sleep((DWORD)ms);
}

int64_t jig_os_getcwd_into(const void* out_sl) {
    if (!out_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)out_sl;
    if (!out->ptr || out->len == 0) return -1;
    char tmp[4096];
    DWORD len = GetCurrentDirectoryA((DWORD)sizeof(tmp), tmp);
    if (len == 0 || len >= sizeof(tmp) || (size_t)len > out->len) return -1;
    memcpy(out->ptr, tmp, (size_t)len);
    return (int64_t)len;
}

int32_t jig_os_chdir(const void* path_sl) {
    char pbuf[4096];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    return SetCurrentDirectoryA(pbuf) ? 0 : -1;
}

int32_t jig_os_setenv(const void* key_sl, const void* val_sl) {
    char kbuf[512], vbuf[4096];
    if (!jig_os_copy_cstr(key_sl, kbuf, sizeof(kbuf))) return -1;
    if (!jig_os_copy_cstr(val_sl, vbuf, sizeof(vbuf))) return -1;
    SetEnvironmentVariableA(kbuf, vbuf);
    char kv[4620];
    snprintf(kv, sizeof(kv), "%s=%s", kbuf, vbuf);
    return (_putenv(kv) == 0) ? 0 : -1;
}

int32_t jig_os_unsetenv(const void* key_sl) {
    char kbuf[512];
    if (!jig_os_copy_cstr(key_sl, kbuf, sizeof(kbuf))) return -1;
    SetEnvironmentVariableA(kbuf, NULL);
    char kv[520];
    snprintf(kv, sizeof(kv), "%s=", kbuf);
    return (_putenv(kv) == 0) ? 0 : -1;
}

bool jig_os_isatty(int32_t fd) { return _isatty(fd) != 0; }

int64_t jig_os_cpu_count(void) {
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return (si.dwNumberOfProcessors > 0) ? (int64_t)si.dwNumberOfProcessors : 1;
}

/* ---- Winsock2 TCP / IPv6 / UDP / DNS / Non-blocking ---- */
int32_t jig_os_tcp_listen(const uint8_t* host_ptr, size_t host_len, int32_t port) {
    char host[128];
    if (!host_ptr || host_len == 0 || host_len >= sizeof(host) || port < 0 || port > 65535) return -1;
    memcpy(host, host_ptr, host_len);
    host[host_len] = '\0';
    jig_win_wsa_init();
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return -1;
    int opt = 1;
    (void)setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt, sizeof(opt));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) { closesocket(s); return -1; }
    if (bind(s, (struct sockaddr*)&addr, sizeof(addr)) != 0) { closesocket(s); return -1; }
    if (listen(s, 64) != 0) { closesocket(s); return -1; }
    return jig_win_sock_alloc(s);
}

int32_t jig_os_tcp_port(int32_t listener_fd) {
    SOCKET s = jig_win_sock_get(listener_fd);
    if (s == INVALID_SOCKET) return -1;
    struct sockaddr_in addr;
    int len = (int)sizeof(addr);
    memset(&addr, 0, sizeof(addr));
    if (getsockname(s, (struct sockaddr*)&addr, &len) != 0) return -1;
    return (int32_t)ntohs(addr.sin_port);
}

int32_t jig_os_tcp_accept(int32_t listener_fd, int32_t timeout_ms) {
    SOCKET s = jig_win_sock_get(listener_fd);
    if (s == INVALID_SOCKET) return -1;
    WSAPOLLFD pfd;
    pfd.fd = s;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = WSAPoll(&pfd, 1, timeout_ms);
    if (pr == 0) return 0;
    if (pr < 0) return -1;
    SOCKET cs = accept(s, NULL, NULL);
    if (cs == INVALID_SOCKET) return -1;
    return jig_win_sock_alloc(cs);
}

int64_t jig_os_tcp_read(int32_t fd, uint8_t* out_ptr, size_t out_cap, int32_t timeout_ms) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || !out_ptr || out_cap == 0) return -1;
    if (timeout_ms >= 0) {
        WSAPOLLFD pfd;
        pfd.fd = s;
        pfd.events = POLLIN;
        pfd.revents = 0;
        if (WSAPoll(&pfd, 1, timeout_ms) <= 0) return -1;
    }
    int cap = (out_cap > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)out_cap;
    int n = recv(s, (char*)out_ptr, cap, 0);
    return (n < 0) ? -1 : (int64_t)n;
}

int32_t jig_os_tcp_write_all(int32_t fd, const uint8_t* ptr, size_t len) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || (!ptr && len > 0)) return -1;
    size_t sent = 0;
    while (sent < len) {
        size_t rem = len - sent;
        int chunk = (rem > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)rem;
        int n = send(s, (const char*)(ptr + sent), chunk, 0);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

void jig_os_tcp_close(int32_t fd) { jig_win_sock_free(fd); }

int32_t jig_os_net_set_nonblocking(int32_t fd, bool nb) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET) return -1;
    u_long mode = nb ? 1UL : 0UL;
    return (ioctlsocket(s, FIONBIO, &mode) == 0) ? 0 : -1;
}

int32_t jig_os_net_tcp_accept_nb(int32_t listen_fd) {
    SOCKET s = jig_win_sock_get(listen_fd);
    if (s == INVALID_SOCKET) return -1;
    SOCKET cs = accept(s, NULL, NULL);
    if (cs != INVALID_SOCKET) {
        int yes = 1;
        setsockopt(cs, IPPROTO_TCP, TCP_NODELAY, (const char*)&yes, sizeof(yes));
        u_long mode = 1UL;
        ioctlsocket(cs, FIONBIO, &mode);
        return jig_win_sock_alloc(cs);
    }
    int err = WSAGetLastError();
    if (err == WSAEWOULDBLOCK) return -2;
    return -1;
}

int64_t jig_os_net_tcp_read_nb(int32_t fd, const void* buf_sl) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || !buf_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    if (!out->ptr || out->len == 0) return 0;
    int cap = (out->len > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)out->len;
    int n = recv(s, (char*)out->ptr, cap, 0);
    if (n >= 0) return (int64_t)n;
    return (WSAGetLastError() == WSAEWOULDBLOCK) ? -2 : -1;
}

int64_t jig_os_net_tcp_write_nb(int32_t fd, const void* data_sl) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || !data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    if (!d->ptr || d->len == 0) return 0;
    int chunk = (d->len > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)d->len;
    int n = send(s, (const char*)d->ptr, chunk, 0);
    if (n >= 0) return (int64_t)n;
    return (WSAGetLastError() == WSAEWOULDBLOCK) ? -2 : -1;
}

int64_t jig_os_net_tcp_read_nb_raw(int32_t fd, size_t dst, size_t off, size_t max_len) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || dst == 0 || max_len == 0) return -1;
    int cap = (max_len > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)max_len;
    int n = recv(s, (char*)(((uint8_t*)(uintptr_t)dst) + off), cap, 0);
    if (n >= 0) return (int64_t)n;
    return (WSAGetLastError() == WSAEWOULDBLOCK) ? -2 : -1;
}

int64_t jig_os_net_tcp_write_nb_raw(int32_t fd, size_t src, size_t off, size_t len) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || src == 0 || len == 0) return 0;
    int chunk = (len > 0x7FFFFFFFu) ? 0x7FFFFFFF : (int)len;
    int n = send(s, (const char*)(((const uint8_t*)(uintptr_t)src) + off), chunk, 0);
    if (n >= 0) return (int64_t)n;
    return (WSAGetLastError() == WSAEWOULDBLOCK) ? -2 : -1;
}

int64_t jig_os_fd_read_nb(int32_t fd, const void* buf_sl) {
    if (fd >= JIG_WIN_SOCK_BASE) return jig_os_net_tcp_read_nb(fd, buf_sl);
    return jig_os_fs_read(fd, buf_sl);
}

int64_t jig_os_fd_write_nb(int32_t fd, const void* buf_sl) {
    if (fd >= JIG_WIN_SOCK_BASE) return jig_os_net_tcp_write_nb(fd, buf_sl);
    const JigConstSliceU8* d = (const JigConstSliceU8*)buf_sl;
    if (!d || fd < 0) return -1;
    if (d->len == 0) return 0;
    int n = _write(fd, d->ptr, (unsigned int)d->len);
    return (n < 0) ? -1 : (int64_t)n;
}

int32_t jig_os_net_tcp_listen_v6(uint16_t port) {
    jig_win_wsa_init();
    SOCKET s = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return -1;
    int yes = 1, no = 0;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char*)&yes, sizeof(yes));
    setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (const char*)&no, sizeof(no));
    struct sockaddr_in6 addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin6_family = AF_INET6;
    addr.sin6_addr = in6addr_any;
    addr.sin6_port = htons(port);
    if (bind(s, (struct sockaddr*)&addr, sizeof(addr)) != 0) { closesocket(s); return -1; }
    if (listen(s, 512) != 0) { closesocket(s); return -1; }
    return jig_win_sock_alloc(s);
}

int32_t jig_os_net_udp_bind(uint16_t port) {
    jig_win_wsa_init();
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return -1;
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char*)&yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (bind(s, (struct sockaddr*)&addr, sizeof(addr)) != 0) { closesocket(s); return -1; }
    return jig_win_sock_alloc(s);
}

int32_t jig_os_net_local_port(int32_t fd) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET) return -1;
    struct sockaddr_storage ss;
    int slen = (int)sizeof(ss);
    if (getsockname(s, (struct sockaddr*)&ss, &slen) != 0) return -1;
    if (ss.ss_family == AF_INET) return (int32_t)ntohs(((struct sockaddr_in*)&ss)->sin_port);
    if (ss.ss_family == AF_INET6) return (int32_t)ntohs(((struct sockaddr_in6*)&ss)->sin6_port);
    return -1;
}

int64_t jig_os_net_udp_send_to_loopback(int32_t fd, uint16_t port, const void* data_sl) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || !data_sl) return -1;
    const JigConstSliceU8* d = (const JigConstSliceU8*)data_sl;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    dst.sin_port = htons(port);
    int n = sendto(s, (const char*)d->ptr, (int)d->len, 0, (struct sockaddr*)&dst, (int)sizeof(dst));
    return (n < 0) ? -1 : (int64_t)n;
}

int64_t jig_os_net_udp_recv_from(int32_t fd, const void* buf_sl, const void* out_port_sl) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET || !buf_sl) return -1;
    const JigSliceU8* out = (const JigSliceU8*)buf_sl;
    struct sockaddr_in src;
    int slen = (int)sizeof(src);
    int n = recvfrom(s, (char*)out->ptr, (int)out->len, 0, (struct sockaddr*)&src, &slen);
    if (n < 0) return -1;
    if (out_port_sl) {
        const JigSliceI32* psl = (const JigSliceI32*)out_port_sl;
        if (psl->ptr && psl->len >= 1) psl->ptr[0] = (int32_t)ntohs(src.sin_port);
    }
    return (int64_t)n;
}

typedef struct {
    ADDRESS_FAMILY sun_family;
    char sun_path[108];
} JigWinSockAddrUn;

int32_t jig_os_net_unix_listen(const void* path_sl) {
    char pbuf[108];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    (void)_unlink(pbuf);
    jig_win_wsa_init();
    SOCKET s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return -1;
    JigWinSockAddrUn addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, pbuf, sizeof(addr.sun_path) - 1);
    if (bind(s, (struct sockaddr*)&addr, (int)sizeof(addr)) != 0) { closesocket(s); return -1; }
    if (listen(s, 512) != 0) { closesocket(s); return -1; }
    return jig_win_sock_alloc(s);
}

int32_t jig_os_net_unix_connect(const void* path_sl) {
    char pbuf[108];
    if (!jig_os_copy_cstr(path_sl, pbuf, sizeof(pbuf))) return -1;
    jig_win_wsa_init();
    SOCKET s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return -1;
    JigWinSockAddrUn addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, pbuf, sizeof(addr.sun_path) - 1);
    if (connect(s, (struct sockaddr*)&addr, (int)sizeof(addr)) != 0) { closesocket(s); return -1; }
    return jig_win_sock_alloc(s);
}

int32_t jig_os_tcp_connect(const void* host_sl, int32_t port) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    char pbuf[16];
    snprintf(pbuf, sizeof(pbuf), "%d", port);
    jig_win_wsa_init();
    struct addrinfo hints, *res = NULL, *p = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, pbuf, &hints, &res) != 0) return -1;
    SOCKET s = INVALID_SOCKET;
    for (p = res; p != NULL; p = p->ai_next) {
        s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, p->ai_addr, (int)p->ai_addrlen) == 0) break;
        closesocket(s);
        s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    return (s == INVALID_SOCKET) ? -1 : jig_win_sock_alloc(s);
}

int64_t jig_os_dns_resolve_v4(const void* host_sl) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    jig_win_wsa_init();
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, NULL, &hints, &res) != 0 || !res) return -1;
    struct sockaddr_in* sin = (struct sockaddr_in*)res->ai_addr;
    uint32_t ip = ntohl(sin->sin_addr.s_addr);
    freeaddrinfo(res);
    return (int64_t)ip;
}

int32_t jig_os_tcp_connect_nb(const void* host_sl, int32_t port) {
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return -1;
    char pbuf[16];
    snprintf(pbuf, sizeof(pbuf), "%d", port);
    jig_win_wsa_init();
    struct addrinfo hints, *res = NULL, *p = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(hbuf, pbuf, &hints, &res) != 0) return -1;
    SOCKET s = INVALID_SOCKET;
    for (p = res; p != NULL; p = p->ai_next) {
        s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        u_long mode = 1UL;
        ioctlsocket(s, FIONBIO, &mode);
        int rc = connect(s, p->ai_addr, (int)p->ai_addrlen);
        if (rc == 0) break;
        int err = WSAGetLastError();
        if (err == WSAEWOULDBLOCK || err == WSAEINPROGRESS) break;
        closesocket(s);
        s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    return (s == INVALID_SOCKET) ? -1 : jig_win_sock_alloc(s);
}

int32_t jig_os_tcp_connect_check(int32_t fd) {
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET) return -1;
    int err = 0;
    int len = (int)sizeof(err);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char*)&err, &len) != 0) return -1;
    return (err == 0) ? 0 : -1;
}

/* ---- WSAPoll Poller & Self-Connected Loopback UDP Wakeup ---- */
#define JIG_WIN_MAX_POLLERS 64
#define JIG_WIN_POLLER_CAP 256

typedef struct {
    int32_t fd;
    uint64_t token;
    int32_t interest;
} JigWinPollEntry;

typedef struct {
    SRWLOCK lock;
    int in_use;
    size_t count;
    JigWinPollEntry entries[JIG_WIN_POLLER_CAP];
} JigWinPoller;

static SRWLOCK g_jig_pollers_lock = SRWLOCK_INIT;
static JigWinPoller g_jig_pollers[JIG_WIN_MAX_POLLERS];

int32_t jig_os_poller_create(void) {
    jig_win_wsa_init();
    AcquireSRWLockExclusive(&g_jig_pollers_lock);
    for (int i = 1; i < JIG_WIN_MAX_POLLERS; i++) {
        if (!g_jig_pollers[i].in_use) {
            memset(&g_jig_pollers[i], 0, sizeof(JigWinPoller));
            InitializeSRWLock(&g_jig_pollers[i].lock);
            g_jig_pollers[i].in_use = 1;
            ReleaseSRWLockExclusive(&g_jig_pollers_lock);
            return (int32_t)i;
        }
    }
    ReleaseSRWLockExclusive(&g_jig_pollers_lock);
    return -1;
}

int32_t jig_os_poller_add(int32_t pfd, int32_t fd, uint64_t token, int32_t interest) {
    if (pfd <= 0 || pfd >= JIG_WIN_MAX_POLLERS || fd < 0) return -1;
    JigWinPoller* p = &g_jig_pollers[pfd];
    AcquireSRWLockExclusive(&p->lock);
    if (!p->in_use || p->count >= JIG_WIN_POLLER_CAP) {
        ReleaseSRWLockExclusive(&p->lock);
        return -1;
    }
    for (size_t i = 0; i < p->count; i++) {
        if (p->entries[i].fd == fd) {
            p->entries[i].token = token;
            p->entries[i].interest = interest;
            ReleaseSRWLockExclusive(&p->lock);
            return 0;
        }
    }
    p->entries[p->count].fd = fd;
    p->entries[p->count].token = token;
    p->entries[p->count].interest = interest;
    p->count += 1;
    ReleaseSRWLockExclusive(&p->lock);
    return 0;
}

int32_t jig_os_poller_mod(int32_t pfd, int32_t fd, uint64_t token, int32_t interest) {
    if (pfd <= 0 || pfd >= JIG_WIN_MAX_POLLERS || fd < 0) return -1;
    JigWinPoller* p = &g_jig_pollers[pfd];
    AcquireSRWLockExclusive(&p->lock);
    if (!p->in_use) { ReleaseSRWLockExclusive(&p->lock); return -1; }
    for (size_t i = 0; i < p->count; i++) {
        if (p->entries[i].fd == fd) {
            p->entries[i].token = token;
            p->entries[i].interest = interest;
            ReleaseSRWLockExclusive(&p->lock);
            return 0;
        }
    }
    ReleaseSRWLockExclusive(&p->lock);
    return -1;
}

int32_t jig_os_poller_del(int32_t pfd, int32_t fd) {
    if (pfd <= 0 || pfd >= JIG_WIN_MAX_POLLERS || fd < 0) return -1;
    JigWinPoller* p = &g_jig_pollers[pfd];
    AcquireSRWLockExclusive(&p->lock);
    if (!p->in_use) { ReleaseSRWLockExclusive(&p->lock); return -1; }
    for (size_t i = 0; i < p->count; i++) {
        if (p->entries[i].fd == fd) {
            p->entries[i] = p->entries[p->count - 1];
            p->count -= 1;
            ReleaseSRWLockExclusive(&p->lock);
            return 0;
        }
    }
    ReleaseSRWLockExclusive(&p->lock);
    return -1;
}

int32_t jig_os_poller_wait(int32_t pfd, const void* tokens_sl, const void* flags_sl, int32_t timeout_ms) {
    if (pfd <= 0 || pfd >= JIG_WIN_MAX_POLLERS || !tokens_sl || !flags_sl) return -1;
    struct { uint64_t* ptr; size_t len; }* tsl = (void*)tokens_sl;
    const JigSliceI32* fsl = (const JigSliceI32*)flags_sl;
    if (!tsl->ptr || !fsl->ptr) return -1;
    size_t max_ev = tsl->len < fsl->len ? tsl->len : fsl->len;
    if (max_ev == 0) return 0;

    JigWinPoller* p = &g_jig_pollers[pfd];
    WSAPOLLFD fds[JIG_WIN_POLLER_CAP];
    uint64_t toks[JIG_WIN_POLLER_CAP];
    size_t nfds = 0;

    AcquireSRWLockShared(&p->lock);
    if (!p->in_use) { ReleaseSRWLockShared(&p->lock); return -1; }
    for (size_t i = 0; i < p->count; i++) {
        SOCKET s = jig_win_sock_get(p->entries[i].fd);
        if (s == INVALID_SOCKET) continue;
        fds[nfds].fd = s;
        fds[nfds].events = 0;
        fds[nfds].revents = 0;
        if (p->entries[i].interest == 0 || p->entries[i].interest == 2) fds[nfds].events |= POLLIN;
        if (p->entries[i].interest == 1 || p->entries[i].interest == 2) fds[nfds].events |= POLLOUT;
        toks[nfds] = p->entries[i].token;
        nfds += 1;
    }
    ReleaseSRWLockShared(&p->lock);

    if (nfds == 0) {
        if (timeout_ms > 0) Sleep((DWORD)timeout_ms);
        return 0;
    }
    int pr = WSAPoll(fds, (ULONG)nfds, timeout_ms);
    if (pr <= 0) return pr;

    int32_t out_n = 0;
    for (size_t i = 0; i < nfds && (size_t)out_n < max_ev; i++) {
        if (fds[i].revents == 0) continue;
        int32_t fl = 0;
        if (fds[i].revents & POLLIN) fl |= 1;
        if (fds[i].revents & POLLOUT) fl |= 2;
        if (fds[i].revents & POLLHUP) fl |= 4;
        if (fds[i].revents & (POLLERR | POLLNVAL)) fl |= 8;
        tsl->ptr[out_n] = toks[i];
        fsl->ptr[out_n] = fl;
        out_n += 1;
    }
    return out_n;
}

void jig_os_poller_close(int32_t pfd) {
    if (pfd <= 0 || pfd >= JIG_WIN_MAX_POLLERS) return;
    AcquireSRWLockExclusive(&g_jig_pollers_lock);
    g_jig_pollers[pfd].in_use = 0;
    g_jig_pollers[pfd].count = 0;
    ReleaseSRWLockExclusive(&g_jig_pollers_lock);
}

int32_t jig_os_wakeup_create(void) {
    jig_win_wsa_init();
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return -1;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(s, (struct sockaddr*)&addr, sizeof(addr)) != 0) { closesocket(s); return -1; }
    int alen = (int)sizeof(addr);
    if (getsockname(s, (struct sockaddr*)&addr, &alen) != 0) { closesocket(s); return -1; }
    if (connect(s, (struct sockaddr*)&addr, sizeof(addr)) != 0) { closesocket(s); return -1; }
    u_long mode = 1UL;
    ioctlsocket(s, FIONBIO, &mode);
    return jig_win_sock_alloc(s);
}

int32_t jig_os_wakeup_signal(int32_t wfd) {
    SOCKET s = jig_win_sock_get(wfd);
    if (s == INVALID_SOCKET) return -1;
    uint8_t b = 1;
    int n = send(s, (const char*)&b, 1, 0);
    if (n == 1) return 0;
    return (WSAGetLastError() == WSAEWOULDBLOCK) ? 0 : -1;
}

int32_t jig_os_wakeup_drain(int32_t wfd) {
    SOCKET s = jig_win_sock_get(wfd);
    if (s == INVALID_SOCKET) return -1;
    char buf[64];
    for (;;) {
        int n = recv(s, buf, (int)sizeof(buf), 0);
        if (n <= 0) break;
    }
    return 0;
}

void jig_os_wakeup_close(int32_t wfd) { jig_win_sock_free(wfd); }

/* ---- Dynamic OpenSSL 3.x / 1.1.x TLS Loader on Windows (LoadLibraryA) ---- */
typedef void* (*jig_wssl_method_fn)(void);
typedef void* (*jig_wssl_ctx_new_fn)(const void*);
typedef void  (*jig_wssl_ctx_free_fn)(void*);
typedef int   (*jig_wssl_ctx_def_verify_fn)(void*);
typedef void  (*jig_wssl_ctx_set_verify_fn)(void*, int, void*);
typedef int   (*jig_wssl_ctx_use_file_fn)(void*, const char*, int);
typedef void* (*jig_wssl_new_fn)(void*);
typedef void  (*jig_wssl_free_fn)(void*);
typedef int   (*jig_wssl_set_fd_fn)(void*, int);
typedef long  (*jig_wssl_ctrl_fn)(void*, int, long, void*);
typedef int   (*jig_wssl_set1_host_fn)(void*, const char*);
typedef int   (*jig_wssl_handshake_fn)(void*);
typedef int   (*jig_wssl_rw_fn)(void*, void*, int);
typedef int   (*jig_wssl_write_fn)(void*, const void*, int);
typedef int   (*jig_wssl_shutdown_fn)(void*);

typedef struct {
    int ready;
    HMODULE lib;
    jig_wssl_method_fn client_method;
    jig_wssl_method_fn server_method;
    jig_wssl_ctx_new_fn ctx_new;
    jig_wssl_ctx_free_fn ctx_free;
    jig_wssl_ctx_def_verify_fn ctx_set_default_verify_paths;
    jig_wssl_ctx_set_verify_fn ctx_set_verify;
    jig_wssl_ctx_use_file_fn ctx_use_cert_file;
    jig_wssl_ctx_use_file_fn ctx_use_key_file;
    jig_wssl_new_fn ssl_new;
    jig_wssl_free_fn ssl_free;
    jig_wssl_set_fd_fn ssl_set_fd;
    jig_wssl_ctrl_fn ssl_ctrl;
    jig_wssl_set1_host_fn ssl_set1_host;
    jig_wssl_handshake_fn ssl_connect;
    jig_wssl_handshake_fn ssl_accept;
    jig_wssl_rw_fn ssl_read;
    jig_wssl_write_fn ssl_write;
    jig_wssl_shutdown_fn ssl_shutdown;
} JigWinSslApi;

static JigWinSslApi g_wssl_api;
static INIT_ONCE g_wssl_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK jig_wssl_init_cb(PINIT_ONCE once, PVOID param, PVOID* ctx) {
    (void)once; (void)param; (void)ctx;
    memset(&g_wssl_api, 0, sizeof(g_wssl_api));
    HMODULE h = LoadLibraryA("libssl-3-x64.dll");
    if (!h) h = LoadLibraryA("libssl-1_1-x64.dll");
    if (!h) h = LoadLibraryA("libssl.dll");
    if (!h) return TRUE;
    g_wssl_api.lib = h;
    g_wssl_api.client_method = (jig_wssl_method_fn)(void*)GetProcAddress(h, "TLS_client_method");
    g_wssl_api.server_method = (jig_wssl_method_fn)(void*)GetProcAddress(h, "TLS_server_method");
    g_wssl_api.ctx_new = (jig_wssl_ctx_new_fn)(void*)GetProcAddress(h, "SSL_CTX_new");
    g_wssl_api.ctx_free = (jig_wssl_ctx_free_fn)(void*)GetProcAddress(h, "SSL_CTX_free");
    g_wssl_api.ctx_set_default_verify_paths = (jig_wssl_ctx_def_verify_fn)(void*)GetProcAddress(h, "SSL_CTX_set_default_verify_paths");
    g_wssl_api.ctx_set_verify = (jig_wssl_ctx_set_verify_fn)(void*)GetProcAddress(h, "SSL_CTX_set_verify");
    g_wssl_api.ctx_use_cert_file = (jig_wssl_ctx_use_file_fn)(void*)GetProcAddress(h, "SSL_CTX_use_certificate_file");
    g_wssl_api.ctx_use_key_file = (jig_wssl_ctx_use_file_fn)(void*)GetProcAddress(h, "SSL_CTX_use_PrivateKey_file");
    g_wssl_api.ssl_new = (jig_wssl_new_fn)(void*)GetProcAddress(h, "SSL_new");
    g_wssl_api.ssl_free = (jig_wssl_free_fn)(void*)GetProcAddress(h, "SSL_free");
    g_wssl_api.ssl_set_fd = (jig_wssl_set_fd_fn)(void*)GetProcAddress(h, "SSL_set_fd");
    g_wssl_api.ssl_ctrl = (jig_wssl_ctrl_fn)(void*)GetProcAddress(h, "SSL_ctrl");
    g_wssl_api.ssl_set1_host = (jig_wssl_set1_host_fn)(void*)GetProcAddress(h, "SSL_set1_host");
    g_wssl_api.ssl_connect = (jig_wssl_handshake_fn)(void*)GetProcAddress(h, "SSL_connect");
    g_wssl_api.ssl_accept = (jig_wssl_handshake_fn)(void*)GetProcAddress(h, "SSL_accept");
    g_wssl_api.ssl_read = (jig_wssl_rw_fn)(void*)GetProcAddress(h, "SSL_read");
    g_wssl_api.ssl_write = (jig_wssl_write_fn)(void*)GetProcAddress(h, "SSL_write");
    g_wssl_api.ssl_shutdown = (jig_wssl_shutdown_fn)(void*)GetProcAddress(h, "SSL_shutdown");
    if (g_wssl_api.client_method && g_wssl_api.server_method && g_wssl_api.ctx_new &&
        g_wssl_api.ctx_free && g_wssl_api.ssl_new && g_wssl_api.ssl_free &&
        g_wssl_api.ssl_set_fd && g_wssl_api.ssl_connect && g_wssl_api.ssl_accept &&
        g_wssl_api.ssl_read && g_wssl_api.ssl_write && g_wssl_api.ssl_shutdown) {
        g_wssl_api.ready = 1;
    }
    return TRUE;
}

/* ---- Native Zero-Dependency Windows SChannel SSPI (TLS 1.2/1.3 via secur32.dll) ---- */
typedef PSecurityFunctionTableA (SEC_ENTRY *jig_win_init_sec_iface_fn)(void);

static PSecurityFunctionTableA g_wsch_sspi = NULL;
static INIT_ONCE g_wsch_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK jig_wsch_init_cb(PINIT_ONCE once, PVOID param, PVOID* ctx) {
    (void)once; (void)param; (void)ctx;
    HMODULE h = LoadLibraryA("secur32.dll");
    if (!h) return TRUE;
    jig_win_init_sec_iface_fn init_fn = (jig_win_init_sec_iface_fn)(void*)GetProcAddress(h, "InitSecurityInterfaceA");
    if (init_fn) {
        g_wsch_sspi = init_fn();
    }
    return TRUE;
}

static int jig_wsch_ready(void) {
    InitOnceExecuteOnce(&g_wsch_once, jig_wsch_init_cb, NULL, NULL);
    return (g_wsch_sspi &&
            g_wsch_sspi->AcquireCredentialsHandleA &&
            g_wsch_sspi->InitializeSecurityContextA &&
            g_wsch_sspi->DeleteSecurityContext &&
            g_wsch_sspi->FreeCredentialsHandle &&
            g_wsch_sspi->FreeContextBuffer &&
            g_wsch_sspi->QueryContextAttributesA &&
            g_wsch_sspi->EncryptMessage &&
            g_wsch_sspi->DecryptMessage) ? 1 : 0;
}

static int jig_win_send_all(SOCKET s, const uint8_t* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int chunk = (len - sent > 65536) ? 65536 : (int)(len - sent);
        int n = send(s, (const char*)(data + sent), chunk, 0);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

typedef struct {
    int is_schannel;
    int32_t fd;
    /* OpenSSL fallback fields (used for server_ctx / accept when libssl DLL is present) */
    void* ssl;
    void* owned_ctx;
    /* Native SChannel SSPI fields */
    SOCKET sock;
    CredHandle cred;
    CtxtHandle ctxt;
    int has_cred;
    int has_ctxt;
    SecPkgContext_StreamSizes sizes;
    uint8_t* enc_buf;
    size_t enc_len;
    size_t enc_cap;
    uint8_t* dec_buf;
    size_t dec_off;
    size_t dec_len;
    size_t dec_cap;
    int eof;
} JigWinTlsConn;

static int jig_wsch_ensure_enc_cap(JigWinTlsConn* c, size_t need) {
    if (c->enc_cap >= need) return 1;
    size_t ncap = c->enc_cap ? c->enc_cap : 32768;
    while (ncap < need) ncap *= 2;
    if (ncap > 4 * 1024 * 1024) return 0;
    uint8_t* p = (uint8_t*)realloc(c->enc_buf, ncap);
    if (!p) return 0;
    c->enc_buf = p;
    c->enc_cap = ncap;
    return 1;
}

static int jig_wsch_stash_dec(JigWinTlsConn* c, const uint8_t* data, size_t len) {
    if (len == 0) return 1;
    if (c->dec_off == c->dec_len) {
        c->dec_off = 0;
        c->dec_len = 0;
    } else if (c->dec_off > 0) {
        memmove(c->dec_buf, c->dec_buf + c->dec_off, c->dec_len - c->dec_off);
        c->dec_len -= c->dec_off;
        c->dec_off = 0;
    }
    if (c->dec_len + len > c->dec_cap) {
        size_t ncap = c->dec_cap ? c->dec_cap : 16384;
        while (ncap < c->dec_len + len) ncap *= 2;
        if (ncap > 4 * 1024 * 1024) return 0;
        uint8_t* p = (uint8_t*)realloc(c->dec_buf, ncap);
        if (!p) return 0;
        c->dec_buf = p;
        c->dec_cap = ncap;
    }
    memcpy(c->dec_buf + c->dec_len, data, len);
    c->dec_len += len;
    return 1;
}

static void jig_wsch_free(JigWinTlsConn* c) {
    if (!c) return;
    if (c->has_ctxt && g_wsch_sspi) {
        g_wsch_sspi->DeleteSecurityContext(&c->ctxt);
        c->has_ctxt = 0;
    }
    if (c->has_cred && g_wsch_sspi) {
        g_wsch_sspi->FreeCredentialsHandle(&c->cred);
        c->has_cred = 0;
    }
    free(c->enc_buf);
    free(c->dec_buf);
    if (c->fd >= 0) jig_os_tcp_close(c->fd);
    free(c);
}

int32_t jig_os_tls_available(void) {
    if (jig_wsch_ready()) return 1;
    InitOnceExecuteOnce(&g_wssl_once, jig_wssl_init_cb, NULL, NULL);
    return g_wssl_api.ready;
}

int64_t jig_os_tls_connect(const void* host_sl, int32_t port, bool verify_peer) {
    if (!jig_wsch_ready()) return 0;
    char hbuf[512];
    if (!jig_os_copy_cstr(host_sl, hbuf, sizeof(hbuf))) return 0;
    int32_t fd = jig_os_tcp_connect(host_sl, port);
    if (fd < 0) return 0;
    SOCKET s = jig_win_sock_get(fd);
    if (s == INVALID_SOCKET) { jig_os_tcp_close(fd); return 0; }

    JigWinTlsConn* c = (JigWinTlsConn*)calloc(1, sizeof(JigWinTlsConn));
    if (!c) { jig_os_tcp_close(fd); return 0; }
    c->is_schannel = 1;
    c->fd = fd;
    c->sock = s;
    if (!jig_wsch_ensure_enc_cap(c, 32768)) { jig_wsch_free(c); return 0; }

    SCHANNEL_CRED sc;
    memset(&sc, 0, sizeof(sc));
    sc.dwVersion = SCHANNEL_CRED_VERSION;
    sc.dwFlags = SCH_CRED_NO_DEFAULT_CREDS | SCH_USE_STRONG_CRYPTO;
    if (verify_peer) {
        sc.dwFlags |= SCH_CRED_AUTO_CRED_VALIDATION;
    } else {
        sc.dwFlags |= SCH_CRED_MANUAL_CRED_VALIDATION | SCH_CRED_IGNORE_NO_REVOCATION_CHECK | SCH_CRED_IGNORE_REVOCATION_OFFLINE;
    }

    TimeStamp ts;
    SECURITY_STATUS st = g_wsch_sspi->AcquireCredentialsHandleA(
        NULL, (SEC_CHAR*)UNISP_NAME_A, SECPKG_CRED_OUTBOUND, NULL, &sc, NULL, NULL, &c->cred, &ts);
    if (st != SEC_E_OK) { jig_wsch_free(c); return 0; }
    c->has_cred = 1;

    DWORD req_flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT |
                      ISC_REQ_CONFIDENTIALITY | ISC_REQ_EXTENDED_ERROR |
                      ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM;
    if (!verify_peer) req_flags |= ISC_REQ_MANUAL_CRED_VALIDATION;
    DWORD out_flags = 0;

    /* Initial ClientHello */
    SecBuffer out_bufs[1];
    out_bufs[0].pvBuffer = NULL;
    out_bufs[0].BufferType = SECBUFFER_TOKEN;
    out_bufs[0].cbBuffer = 0;
    SecBufferDesc out_desc;
    out_desc.ulVersion = SECBUFFER_VERSION;
    out_desc.cBuffers = 1;
    out_desc.pBuffers = out_bufs;

    st = g_wsch_sspi->InitializeSecurityContextA(
        &c->cred, NULL, (SEC_CHAR*)hbuf, req_flags, 0, 0, NULL, 0,
        &c->ctxt, &out_desc, &out_flags, &ts);
    if (st != SEC_I_CONTINUE_NEEDED) {
        if (out_bufs[0].pvBuffer) g_wsch_sspi->FreeContextBuffer(out_bufs[0].pvBuffer);
        jig_wsch_free(c);
        return 0;
    }
    c->has_ctxt = 1;
    if (out_bufs[0].pvBuffer && out_bufs[0].cbBuffer > 0) {
        int sres = jig_win_send_all(s, (const uint8_t*)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer);
        g_wsch_sspi->FreeContextBuffer(out_bufs[0].pvBuffer);
        if (sres != 0) { jig_wsch_free(c); return 0; }
    }

    /* Handshake loop */
    while (st == SEC_I_CONTINUE_NEEDED || st == SEC_E_INCOMPLETE_MESSAGE || st == SEC_I_INCOMPLETE_CREDENTIALS) {
        if (c->enc_len == 0 || st == SEC_E_INCOMPLETE_MESSAGE) {
            if (c->enc_cap - c->enc_len < 4096) {
                if (!jig_wsch_ensure_enc_cap(c, c->enc_cap * 2)) { jig_wsch_free(c); return 0; }
            }
            int r = recv(s, (char*)(c->enc_buf + c->enc_len), (int)(c->enc_cap - c->enc_len), 0);
            if (r <= 0) { jig_wsch_free(c); return 0; }
            c->enc_len += (size_t)r;
        }

        SecBuffer in_bufs[2];
        in_bufs[0].pvBuffer = c->enc_buf;
        in_bufs[0].cbBuffer = (unsigned long)c->enc_len;
        in_bufs[0].BufferType = SECBUFFER_TOKEN;
        in_bufs[1].pvBuffer = NULL;
        in_bufs[1].cbBuffer = 0;
        in_bufs[1].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc in_desc;
        in_desc.ulVersion = SECBUFFER_VERSION;
        in_desc.cBuffers = 2;
        in_desc.pBuffers = in_bufs;

        out_bufs[0].pvBuffer = NULL;
        out_bufs[0].BufferType = SECBUFFER_TOKEN;
        out_bufs[0].cbBuffer = 0;

        st = g_wsch_sspi->InitializeSecurityContextA(
            &c->cred, &c->ctxt, (SEC_CHAR*)hbuf, req_flags, 0, 0, &in_desc, 0,
            NULL, &out_desc, &out_flags, &ts);

        if (st == SEC_E_OK || st == SEC_I_CONTINUE_NEEDED ||
            (FAILED(st) && (out_flags & ISC_RET_EXTENDED_ERROR))) {
            if (out_bufs[0].pvBuffer && out_bufs[0].cbBuffer > 0) {
                int sres = jig_win_send_all(s, (const uint8_t*)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer);
                g_wsch_sspi->FreeContextBuffer(out_bufs[0].pvBuffer);
                if (sres != 0) { jig_wsch_free(c); return 0; }
            }
        } else if (out_bufs[0].pvBuffer) {
            g_wsch_sspi->FreeContextBuffer(out_bufs[0].pvBuffer);
        }

        if (st == SEC_E_INCOMPLETE_MESSAGE) {
            continue;
        }
        if (st != SEC_E_OK && st != SEC_I_CONTINUE_NEEDED && st != SEC_I_INCOMPLETE_CREDENTIALS) {
            jig_wsch_free(c);
            return 0;
        }

        if (in_bufs[1].BufferType == SECBUFFER_EXTRA && in_bufs[1].cbBuffer > 0) {
            size_t extra = (size_t)in_bufs[1].cbBuffer;
            memmove(c->enc_buf, c->enc_buf + (c->enc_len - extra), extra);
            c->enc_len = extra;
        } else {
            c->enc_len = 0;
        }

        if (st == SEC_E_OK) break;
    }

    if (g_wsch_sspi->QueryContextAttributesA(&c->ctxt, SECPKG_ATTR_STREAM_SIZES, &c->sizes) != SEC_E_OK) {
        jig_wsch_free(c);
        return 0;
    }
    return (int64_t)(uintptr_t)c;
}

int64_t jig_os_tls_server_ctx_create(const void* cert_path_sl, const void* key_path_sl) {
    InitOnceExecuteOnce(&g_wssl_once, jig_wssl_init_cb, NULL, NULL);
    if (!g_wssl_api.ready) return 0;
    char cbuf[1024], kbuf[1024];
    if (!jig_os_copy_cstr(cert_path_sl, cbuf, sizeof(cbuf))) return 0;
    if (!jig_os_copy_cstr(key_path_sl, kbuf, sizeof(kbuf))) return 0;
    void* ctx = g_wssl_api.ctx_new(g_wssl_api.server_method());
    if (!ctx) return 0;
    if (!g_wssl_api.ctx_use_cert_file || g_wssl_api.ctx_use_cert_file(ctx, cbuf, 1) != 1) {
        g_wssl_api.ctx_free(ctx); return 0;
    }
    if (!g_wssl_api.ctx_use_key_file || g_wssl_api.ctx_use_key_file(ctx, kbuf, 1) != 1) {
        g_wssl_api.ctx_free(ctx); return 0;
    }
    return (int64_t)(uintptr_t)ctx;
}

void jig_os_tls_server_ctx_destroy(int64_t ctx_handle) {
    InitOnceExecuteOnce(&g_wssl_once, jig_wssl_init_cb, NULL, NULL);
    if (!ctx_handle || !g_wssl_api.ready) return;
    g_wssl_api.ctx_free((void*)(uintptr_t)ctx_handle);
}

int64_t jig_os_tls_accept_fd(int64_t ctx_handle, int32_t client_fd) {
    InitOnceExecuteOnce(&g_wssl_once, jig_wssl_init_cb, NULL, NULL);
    if (!ctx_handle || client_fd < 0 || !g_wssl_api.ready) {
        if (client_fd >= 0) jig_os_tcp_close(client_fd);
        return 0;
    }
    SOCKET s = jig_win_sock_get(client_fd);
    void* ctx = (void*)(uintptr_t)ctx_handle;
    void* ssl = g_wssl_api.ssl_new(ctx);
    if (!ssl) { jig_os_tcp_close(client_fd); return 0; }
    g_wssl_api.ssl_set_fd(ssl, (int)s);
    if (g_wssl_api.ssl_accept(ssl) != 1) {
        g_wssl_api.ssl_free(ssl); jig_os_tcp_close(client_fd); return 0;
    }
    JigWinTlsConn* conn = (JigWinTlsConn*)calloc(1, sizeof(JigWinTlsConn));
    if (!conn) {
        g_wssl_api.ssl_shutdown(ssl); g_wssl_api.ssl_free(ssl);
        jig_os_tcp_close(client_fd); return 0;
    }
    conn->is_schannel = 0; conn->ssl = ssl; conn->owned_ctx = NULL; conn->fd = client_fd;
    return (int64_t)(uintptr_t)conn;
}

int64_t jig_os_tls_read(int64_t conn_handle, const void* buf_sl) {
    if (!conn_handle || !buf_sl) return -1;
    JigWinTlsConn* c = (JigWinTlsConn*)(uintptr_t)conn_handle;
    const JigSliceU8* sl = (const JigSliceU8*)buf_sl;
    if (sl->len == 0) return 0;

    if (!c->is_schannel) {
        if (!g_wssl_api.ready) return -1;
        int cap = sl->len > 1073741824 ? 1073741824 : (int)sl->len;
        int n = g_wssl_api.ssl_read(c->ssl, sl->ptr, cap);
        return n < 0 ? -1 : (int64_t)n;
    }

    if (c->dec_len > c->dec_off) {
        size_t avail = c->dec_len - c->dec_off;
        size_t take = avail < sl->len ? avail : sl->len;
        memcpy(sl->ptr, c->dec_buf + c->dec_off, take);
        c->dec_off += take;
        if (c->dec_off == c->dec_len) { c->dec_off = 0; c->dec_len = 0; }
        return (int64_t)take;
    }
    if (c->eof) return 0;

    for (;;) {
        if (c->enc_len > 0) {
            SecBuffer bufs[4];
            bufs[0].pvBuffer = c->enc_buf;
            bufs[0].cbBuffer = (unsigned long)c->enc_len;
            bufs[0].BufferType = SECBUFFER_DATA;
            bufs[1].pvBuffer = NULL; bufs[1].cbBuffer = 0; bufs[1].BufferType = SECBUFFER_EMPTY;
            bufs[2].pvBuffer = NULL; bufs[2].cbBuffer = 0; bufs[2].BufferType = SECBUFFER_EMPTY;
            bufs[3].pvBuffer = NULL; bufs[3].cbBuffer = 0; bufs[3].BufferType = SECBUFFER_EMPTY;
            SecBufferDesc desc;
            desc.ulVersion = SECBUFFER_VERSION;
            desc.cBuffers = 4;
            desc.pBuffers = bufs;

            SECURITY_STATUS st = g_wsch_sspi->DecryptMessage(&c->ctxt, &desc, 0, NULL);
            if (st == SEC_E_OK || st == SEC_I_CONTEXT_EXPIRED || st == SEC_I_RENEGOTIATE) {
                SecBuffer* data_buf = NULL;
                SecBuffer* extra_buf = NULL;
                for (int i = 0; i < 4; i++) {
                    if (bufs[i].BufferType == SECBUFFER_DATA && !data_buf) data_buf = &bufs[i];
                    else if (bufs[i].BufferType == SECBUFFER_EXTRA && !extra_buf) extra_buf = &bufs[i];
                }
                size_t copied = 0;
                if (data_buf && data_buf->cbBuffer > 0) {
                    size_t dlen = (size_t)data_buf->cbBuffer;
                    copied = dlen < sl->len ? dlen : sl->len;
                    memcpy(sl->ptr, data_buf->pvBuffer, copied);
                    if (dlen > copied) {
                        if (!jig_wsch_stash_dec(c, (const uint8_t*)data_buf->pvBuffer + copied, dlen - copied)) {
                            return -1;
                        }
                    }
                }
                if (extra_buf && extra_buf->cbBuffer > 0) {
                    size_t ex = (size_t)extra_buf->cbBuffer;
                    memmove(c->enc_buf, extra_buf->pvBuffer, ex);
                    c->enc_len = ex;
                } else {
                    c->enc_len = 0;
                }
                if (st == SEC_I_CONTEXT_EXPIRED) {
                    c->eof = 1;
                    return (int64_t)copied;
                }
                if (copied > 0) return (int64_t)copied;
                continue;
            }
            if (st != SEC_E_INCOMPLETE_MESSAGE) {
                return -1;
            }
        }

        if (c->enc_cap - c->enc_len < 4096) {
            if (!jig_wsch_ensure_enc_cap(c, c->enc_cap * 2)) return -1;
        }
        int r = recv(c->sock, (char*)(c->enc_buf + c->enc_len), (int)(c->enc_cap - c->enc_len), 0);
        if (r == 0) {
            c->eof = 1;
            return 0;
        }
        if (r < 0) return -1;
        c->enc_len += (size_t)r;
    }
}

int64_t jig_os_tls_write(int64_t conn_handle, const void* buf_sl) {
    if (!conn_handle || !buf_sl) return -1;
    JigWinTlsConn* c = (JigWinTlsConn*)(uintptr_t)conn_handle;
    const JigConstSliceU8* sl = (const JigConstSliceU8*)buf_sl;
    if (sl->len == 0) return 0;

    if (!c->is_schannel) {
        if (!g_wssl_api.ready) return -1;
        int cap = sl->len > 1073741824 ? 1073741824 : (int)sl->len;
        int n = g_wssl_api.ssl_write(c->ssl, sl->ptr, cap);
        return n < 0 ? -1 : (int64_t)n;
    }

    size_t max_msg = c->sizes.cbMaximumMessage ? (size_t)c->sizes.cbMaximumMessage : 16384;
    size_t frame_cap = (size_t)c->sizes.cbHeader + max_msg + (size_t)c->sizes.cbTrailer;
    uint8_t* frame = (uint8_t*)malloc(frame_cap);
    if (!frame) return -1;

    size_t total = 0;
    while (total < sl->len) {
        size_t chunk = sl->len - total;
        if (chunk > max_msg) chunk = max_msg;
        memcpy(frame + c->sizes.cbHeader, sl->ptr + total, chunk);

        SecBuffer bufs[4];
        bufs[0].pvBuffer = frame;
        bufs[0].cbBuffer = c->sizes.cbHeader;
        bufs[0].BufferType = SECBUFFER_STREAM_HEADER;
        bufs[1].pvBuffer = frame + c->sizes.cbHeader;
        bufs[1].cbBuffer = (unsigned long)chunk;
        bufs[1].BufferType = SECBUFFER_DATA;
        bufs[2].pvBuffer = frame + c->sizes.cbHeader + chunk;
        bufs[2].cbBuffer = c->sizes.cbTrailer;
        bufs[2].BufferType = SECBUFFER_STREAM_TRAILER;
        bufs[3].pvBuffer = NULL;
        bufs[3].cbBuffer = 0;
        bufs[3].BufferType = SECBUFFER_EMPTY;

        SecBufferDesc desc;
        desc.ulVersion = SECBUFFER_VERSION;
        desc.cBuffers = 4;
        desc.pBuffers = bufs;

        SECURITY_STATUS st = g_wsch_sspi->EncryptMessage(&c->ctxt, 0, &desc, 0);
        if (st != SEC_E_OK) { free(frame); return -1; }

        size_t wire_len = (size_t)bufs[0].cbBuffer + (size_t)bufs[1].cbBuffer + (size_t)bufs[2].cbBuffer;
        if (jig_win_send_all(c->sock, frame, wire_len) != 0) { free(frame); return -1; }
        total += chunk;
    }
    free(frame);
    return (int64_t)total;
}

void jig_os_tls_close(int64_t conn_handle) {
    if (!conn_handle) return;
    JigWinTlsConn* c = (JigWinTlsConn*)(uintptr_t)conn_handle;
    if (!c->is_schannel) {
        if (g_wssl_api.ready && c->ssl) {
            g_wssl_api.ssl_shutdown(c->ssl);
            g_wssl_api.ssl_free(c->ssl);
        }
        if (g_wssl_api.ready && c->owned_ctx) g_wssl_api.ctx_free(c->owned_ctx);
        if (c->fd >= 0) jig_os_tcp_close(c->fd);
        free(c);
        return;
    }
    /* Send TLS close_notify alert via SChannel shutdown token */
    if (c->has_ctxt && g_wsch_sspi && g_wsch_sspi->ApplyControlToken) {
        DWORD shutdown_type = SCHANNEL_SHUTDOWN;
        SecBuffer sbuf;
        sbuf.pvBuffer = &shutdown_type;
        sbuf.BufferType = SECBUFFER_TOKEN;
        sbuf.cbBuffer = sizeof(shutdown_type);
        SecBufferDesc sdesc;
        sdesc.ulVersion = SECBUFFER_VERSION;
        sdesc.cBuffers = 1;
        sdesc.pBuffers = &sbuf;
        if (g_wsch_sspi->ApplyControlToken(&c->ctxt, &sdesc) == SEC_E_OK) {
            SecBuffer obuf;
            obuf.pvBuffer = NULL;
            obuf.BufferType = SECBUFFER_TOKEN;
            obuf.cbBuffer = 0;
            SecBufferDesc odesc;
            odesc.ulVersion = SECBUFFER_VERSION;
            odesc.cBuffers = 1;
            odesc.pBuffers = &obuf;
            DWORD oflags = 0;
            TimeStamp ts;
            if (g_wsch_sspi->InitializeSecurityContextA(
                    &c->cred, &c->ctxt, NULL,
                    ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                    ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM,
                    0, 0, NULL, 0, NULL, &odesc, &oflags, &ts) == SEC_E_OK) {
                if (obuf.pvBuffer && obuf.cbBuffer > 0) {
                    (void)jig_win_send_all(c->sock, (const uint8_t*)obuf.pvBuffer, obuf.cbBuffer);
                    g_wsch_sspi->FreeContextBuffer(obuf.pvBuffer);
                }
            }
        }
    }
    jig_wsch_free(c);
}

#endif /* _WIN32 && !JIG_FREESTANDING */

/* =========================================================================
 * Phase 3 Zero-LLVM SIMD & Verified Stdlib Hot Kernels
 * Portable C11 + x86_64 SSE2/AVX2/SHA-NI runtime-dispatched kernels.
 * Bit-exact with pure Jig implementations in stdlib/{simd,simd_f32,mem,crypto,sha256}.jig.
 * ========================================================================= */

#if defined(__x86_64__) && !defined(JIG_WASM32) && (defined(__GNUC__) || defined(__clang__))
#include <immintrin.h>
#include <cpuid.h>
#define JIG_X86_SIMD 1
static int jig_x86_has_avx2(void) {
    static int cached = -1;
    if (cached >= 0) return cached;
    unsigned int a = 0, b = 0, c = 0, d = 0;
    if (!__get_cpuid(1, &a, &b, &c, &d)) { cached = 0; return 0; }
    if ((c & (1u << 27)) == 0 || (c & (1u << 28)) == 0) { cached = 0; return 0; } /* OSXSAVE + AVX */
    unsigned int xcr0_lo = 0, xcr0_hi = 0;
    __asm__ __volatile__("xgetbv" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
    if ((xcr0_lo & 0x6u) != 0x6u) { cached = 0; return 0; } /* XMM + YMM state enabled by OS */
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) { cached = 0; return 0; }
    cached = ((b & (1u << 5)) != 0) ? 1 : 0; /* AVX2 */
    return cached;
}
static int jig_x86_has_shani(void) {
    static int cached = -1;
    if (cached >= 0) return cached;
    unsigned int a = 0, b = 0, c = 0, d = 0;
    if (!__get_cpuid(1, &a, &b, &c, &d)) { cached = 0; return 0; }
    if ((c & (1u << 19)) == 0) { cached = 0; return 0; } /* SSE4.1 */
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) { cached = 0; return 0; }
    cached = ((b & (1u << 29)) != 0) ? 1 : 0; /* SHA-NI */
    return cached;
}
#else
#define JIG_X86_SIMD 0
#endif

uint8_t jig_simd_mem_eql(const uint8_t* a, size_t alen, const uint8_t* b, size_t blen) {
    if (alen != blen) return 0;
    if (alen == 0) return 1;
    return memcmp(a, b, alen) == 0 ? 1 : 0;
}

size_t jig_simd_mem_copy(uint8_t* dst, size_t dlen, const uint8_t* src, size_t slen) {
    if (slen > dlen) abort();
    if (slen > 0) memmove(dst, src, slen);
    return slen;
}

void jig_simd_mem_set(uint8_t* dst, size_t dlen, uint8_t val) {
    if (dlen > 0) memset(dst, (int)val, dlen);
}

int64_t jig_simd_mem_index_of_byte(const uint8_t* s, size_t slen, uint8_t needle) {
    if (slen == 0) return -1;
    const void* p = memchr(s, (int)needle, slen);
    return p ? (int64_t)((const uint8_t*)p - s) : -1;
}

#if JIG_X86_SIMD
__attribute__((target("avx2")))
static size_t jig_simd_count_byte_avx2(const uint8_t* s, size_t slen, uint8_t needle) {
    const __m256i vneedle = _mm256_set1_epi8((char)needle);
    size_t cnt = 0;
    size_t i = 0;
    while (i + 32 <= slen) {
        __m256i v = _mm256_loadu_si256((const __m256i*)(s + i));
        uint32_t mask = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, vneedle));
        cnt += (size_t)jig_swar_popcnt64((uint64_t)mask);
        i += 32;
    }
    while (i < slen) {
        cnt += (size_t)(s[i] == needle);
        i++;
    }
    return cnt;
}

__attribute__((target("avx2")))
static void jig_simd_xor_bytes_avx2(uint8_t* dst, const uint8_t* src, size_t n) {
    size_t i = 0;
    while (i + 32 <= n) {
        __m256i a = _mm256_loadu_si256((const __m256i*)(dst + i));
        __m256i b = _mm256_loadu_si256((const __m256i*)(src + i));
        _mm256_storeu_si256((__m256i*)(dst + i), _mm256_xor_si256(a, b));
        i += 32;
    }
    while (i < n) {
        dst[i] ^= src[i];
        i++;
    }
}

__attribute__((target("avx2")))
static uint64_t jig_simd_sum_u8_avx2(const uint8_t* s, size_t slen) {
    const __m256i zero = _mm256_setzero_si256();
    __m256i acc = _mm256_setzero_si256();
    size_t i = 0;
    while (i + 32 <= slen) {
        __m256i v = _mm256_loadu_si256((const __m256i*)(s + i));
        acc = _mm256_add_epi64(acc, _mm256_sad_epu8(v, zero));
        i += 32;
    }
    uint64_t tmp[4];
    _mm256_storeu_si256((__m256i*)tmp, acc);
    uint64_t total = tmp[0] + tmp[1] + tmp[2] + tmp[3];
    while (i < slen) {
        total += (uint64_t)s[i];
        i++;
    }
    return total;
}
#endif

size_t jig_simd_mem_count_byte(const uint8_t* s, size_t slen, uint8_t needle) {
#if JIG_X86_SIMD
    if (slen >= 32 && jig_x86_has_avx2()) {
        return jig_simd_count_byte_avx2(s, slen, needle);
    }
    const __m128i vneedle = _mm_set1_epi8((char)needle);
    size_t cnt = 0;
    size_t i = 0;
    while (i + 16 <= slen) {
        __m128i v = _mm_loadu_si128((const __m128i*)(s + i));
        uint32_t mask = (uint32_t)_mm_movemask_epi8(_mm_cmpeq_epi8(v, vneedle));
        cnt += (size_t)jig_swar_popcnt64((uint64_t)mask);
        i += 16;
    }
    while (i < slen) {
        cnt += (size_t)(s[i] == needle);
        i++;
    }
    return cnt;
#else
    size_t cnt = 0;
    for (size_t i = 0; i < slen; i++) {
        cnt += (size_t)(s[i] == needle);
    }
    return cnt;
#endif
}

size_t jig_simd_xor_bytes(uint8_t* dst, size_t dlen, const uint8_t* src, size_t slen) {
    if (slen > dlen) abort();
    if (slen == 0) return 0;
#if JIG_X86_SIMD
    if (slen >= 32 && jig_x86_has_avx2()) {
        jig_simd_xor_bytes_avx2(dst, src, slen);
        return slen;
    }
    size_t i = 0;
    while (i + 16 <= slen) {
        __m128i a = _mm_loadu_si128((const __m128i*)(dst + i));
        __m128i b = _mm_loadu_si128((const __m128i*)(src + i));
        _mm_storeu_si128((__m128i*)(dst + i), _mm_xor_si128(a, b));
        i += 16;
    }
    while (i < slen) {
        dst[i] ^= src[i];
        i++;
    }
    return slen;
#else
    for (size_t i = 0; i < slen; i++) dst[i] ^= src[i];
    return slen;
#endif
}

uint64_t jig_simd_sum_u8(const uint8_t* s, size_t slen) {
#if JIG_X86_SIMD
    if (slen >= 32 && jig_x86_has_avx2()) {
        return jig_simd_sum_u8_avx2(s, slen);
    }
    const __m128i zero = _mm_setzero_si128();
    __m128i acc = _mm_setzero_si128();
    size_t i = 0;
    while (i + 16 <= slen) {
        __m128i v = _mm_loadu_si128((const __m128i*)(s + i));
        acc = _mm_add_epi64(acc, _mm_sad_epu8(v, zero));
        i += 16;
    }
    uint64_t tmp[2];
    _mm_storeu_si128((__m128i*)tmp, acc);
    uint64_t total = tmp[0] + tmp[1];
    while (i < slen) {
        total += (uint64_t)s[i];
        i++;
    }
    return total;
#else
    uint64_t total = 0;
    for (size_t i = 0; i < slen; i++) total += (uint64_t)s[i];
    return total;
#endif
}

int64_t jig_simd_dot_i64(const int64_t* a, size_t alen, const int64_t* b, size_t blen) {
    if (alen != blen) abort();
    uint64_t s0 = 0, s1 = 0, s2 = 0, s3 = 0;
    size_t i = 0;
    while (i + 4 <= alen) {
        s0 += (uint64_t)a[i]     * (uint64_t)b[i];
        s1 += (uint64_t)a[i + 1] * (uint64_t)b[i + 1];
        s2 += (uint64_t)a[i + 2] * (uint64_t)b[i + 2];
        s3 += (uint64_t)a[i + 3] * (uint64_t)b[i + 3];
        i += 4;
    }
    uint64_t acc = (s0 + s1) + (s2 + s3);
    while (i < alen) {
        acc += (uint64_t)a[i] * (uint64_t)b[i];
        i++;
    }
    return (int64_t)acc;
}

float jig_simd_dot_f32(const float* a, size_t alen, const float* b, size_t blen) {
    if (alen != blen) abort();
#if JIG_X86_SIMD
    __m128 vacc = _mm_setzero_ps();
    size_t i = 0;
    while (i + 4 <= alen) {
        __m128 va = _mm_loadu_ps(a + i);
        __m128 vb = _mm_loadu_ps(b + i);
        vacc = _mm_add_ps(vacc, _mm_mul_ps(va, vb));
        i += 4;
    }
    float tmp[4];
    _mm_storeu_ps(tmp, vacc);
    float acc = (tmp[0] + tmp[1]) + (tmp[2] + tmp[3]);
    while (i < alen) {
        acc = acc + (a[i] * b[i]);
        i++;
    }
    return acc;
#else
    float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f, s3 = 0.0f;
    size_t i = 0;
    while (i + 4 <= alen) {
        s0 = s0 + (a[i] * b[i]);
        s1 = s1 + (a[i + 1] * b[i + 1]);
        s2 = s2 + (a[i + 2] * b[i + 2]);
        s3 = s3 + (a[i + 3] * b[i + 3]);
        i += 4;
    }
    float acc = (s0 + s1) + (s2 + s3);
    while (i < alen) {
        acc = acc + (a[i] * b[i]);
        i++;
    }
    return acc;
#endif
}

/* Slice-by-8 IEEE 802.3 CRC-32 (0xedb88320, bit-exact with stdlib/crypto.jig::crc32_ieee) */
static uint32_t g_jig_crc32_tbl[8][256];
static volatile int g_jig_crc32_ready = 0;

static void jig_crc32_init_tables(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1u) ? ((c >> 1) ^ 0xedb88320u) : (c >> 1);
        }
        g_jig_crc32_tbl[0][i] = c;
    }
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = g_jig_crc32_tbl[0][i];
        for (int t = 1; t < 8; t++) {
            c = g_jig_crc32_tbl[0][c & 0xffu] ^ (c >> 8);
            g_jig_crc32_tbl[t][i] = c;
        }
    }
    g_jig_crc32_ready = 1;
}

uint32_t jig_simd_crc32_ieee(const uint8_t* data, size_t len) {
    if (!g_jig_crc32_ready) jig_crc32_init_tables();
    uint32_t crc = 0xffffffffu;
    size_t i = 0;
    while (i + 8 <= len) {
        uint32_t lo, hi;
        memcpy(&lo, data + i, 4);
        memcpy(&hi, data + i + 4, 4);
        lo ^= crc;
        crc = g_jig_crc32_tbl[7][lo & 0xffu] ^
              g_jig_crc32_tbl[6][(lo >> 8) & 0xffu] ^
              g_jig_crc32_tbl[5][(lo >> 16) & 0xffu] ^
              g_jig_crc32_tbl[4][(lo >> 24) & 0xffu] ^
              g_jig_crc32_tbl[3][hi & 0xffu] ^
              g_jig_crc32_tbl[2][(hi >> 8) & 0xffu] ^
              g_jig_crc32_tbl[1][(hi >> 16) & 0xffu] ^
              g_jig_crc32_tbl[0][(hi >> 24) & 0xffu];
        i += 8;
    }
    while (i < len) {
        crc = g_jig_crc32_tbl[0][(crc ^ data[i]) & 0xffu] ^ (crc >> 8);
        i++;
    }
    return crc ^ 0xffffffffu;
}

/* FIPS 180-4 SHA-256 single-block compress (SHA-NI hardware accelerated on x86_64 when available) */
static const uint32_t g_jig_sha256_k[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

#if JIG_X86_SIMD
__attribute__((target("sha,sse4.1")))
static void jig_simd_sha256_compress_shani(uint32_t state[8], const uint8_t block[64]) {
    __m128i tmp = _mm_loadu_si128((const __m128i*)&state[0]);
    __m128i state1 = _mm_loadu_si128((const __m128i*)&state[4]);
    tmp = _mm_shuffle_epi32(tmp, 0xB1);
    state1 = _mm_shuffle_epi32(state1, 0x1B);
    __m128i state0 = _mm_alignr_epi8(tmp, state1, 8);
    state1 = _mm_blend_epi16(state1, tmp, 0xF0);

    const __m128i abef_save = state0;
    const __m128i cdgh_save = state1;
    const __m128i shuf_mask = _mm_set_epi64x(0x0c0d0e0f08090a0bLL, 0x0405060700010203LL);

    __m128i msg0 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i*)(block + 0)), shuf_mask);
    __m128i msg = _mm_add_epi32(msg0, _mm_set_epi64x(0xe9b5dba5b5c0fbcfLL, 0x71374491428a2f98LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

    __m128i msg1 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i*)(block + 16)), shuf_mask);
    msg = _mm_add_epi32(msg1, _mm_set_epi64x(0xab1c5ed5923f82a4LL, 0x59f111f13956c25bLL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg0 = _mm_sha256msg1_epu32(msg0, msg1);

    __m128i msg2 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i*)(block + 32)), shuf_mask);
    msg = _mm_add_epi32(msg2, _mm_set_epi64x(0x550c7dc3243185beLL, 0x12835b01d807aa98LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg1 = _mm_sha256msg1_epu32(msg1, msg2);

    __m128i msg3 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i*)(block + 48)), shuf_mask);
    msg = _mm_add_epi32(msg3, _mm_set_epi64x(0xc19bf1749bdc06a7LL, 0x80deb1fe72be5d74LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg3, msg2, 4);
    msg0 = _mm_add_epi32(msg0, tmp);
    msg0 = _mm_sha256msg2_epu32(msg0, msg3);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg2 = _mm_sha256msg1_epu32(msg2, msg3);

    msg = _mm_add_epi32(msg0, _mm_set_epi64x(0x240ca1cc0fc19dc6LL, 0xefbe4786e49b69c1LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg0, msg3, 4);
    msg1 = _mm_add_epi32(msg1, tmp);
    msg1 = _mm_sha256msg2_epu32(msg1, msg0);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg3 = _mm_sha256msg1_epu32(msg3, msg0);

    msg = _mm_add_epi32(msg1, _mm_set_epi64x(0x76f988da5cb0a9dcLL, 0x4a7484aa2de92c6fLL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg1, msg0, 4);
    msg2 = _mm_add_epi32(msg2, tmp);
    msg2 = _mm_sha256msg2_epu32(msg2, msg1);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg0 = _mm_sha256msg1_epu32(msg0, msg1);

    msg = _mm_add_epi32(msg2, _mm_set_epi64x(0xbf597fc7b00327c8LL, 0xa831c66d983e5152LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg2, msg1, 4);
    msg3 = _mm_add_epi32(msg3, tmp);
    msg3 = _mm_sha256msg2_epu32(msg3, msg2);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg1 = _mm_sha256msg1_epu32(msg1, msg2);

    msg = _mm_add_epi32(msg3, _mm_set_epi64x(0x1429296706ca6351LL, 0xd5a79147c6e00bf3LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg3, msg2, 4);
    msg0 = _mm_add_epi32(msg0, tmp);
    msg0 = _mm_sha256msg2_epu32(msg0, msg3);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg2 = _mm_sha256msg1_epu32(msg2, msg3);

    msg = _mm_add_epi32(msg0, _mm_set_epi64x(0x53380d134d2c6dfcLL, 0x2e1b213827b70a85LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg0, msg3, 4);
    msg1 = _mm_add_epi32(msg1, tmp);
    msg1 = _mm_sha256msg2_epu32(msg1, msg0);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg3 = _mm_sha256msg1_epu32(msg3, msg0);

    msg = _mm_add_epi32(msg1, _mm_set_epi64x(0x92722c8581c2c92eLL, 0x766a0abb650a7354LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg1, msg0, 4);
    msg2 = _mm_add_epi32(msg2, tmp);
    msg2 = _mm_sha256msg2_epu32(msg2, msg1);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg0 = _mm_sha256msg1_epu32(msg0, msg1);

    msg = _mm_add_epi32(msg2, _mm_set_epi64x(0xc76c51a3c24b8b70LL, 0xa81a664ba2bfe8a1LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg2, msg1, 4);
    msg3 = _mm_add_epi32(msg3, tmp);
    msg3 = _mm_sha256msg2_epu32(msg3, msg2);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg1 = _mm_sha256msg1_epu32(msg1, msg2);

    msg = _mm_add_epi32(msg3, _mm_set_epi64x(0x106aa070f40e3585LL, 0xd6990624d192e819LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg3, msg2, 4);
    msg0 = _mm_add_epi32(msg0, tmp);
    msg0 = _mm_sha256msg2_epu32(msg0, msg3);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg2 = _mm_sha256msg1_epu32(msg2, msg3);

    msg = _mm_add_epi32(msg0, _mm_set_epi64x(0x34b0bcb52748774cLL, 0x1e376c0819a4c116LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg0, msg3, 4);
    msg1 = _mm_add_epi32(msg1, tmp);
    msg1 = _mm_sha256msg2_epu32(msg1, msg0);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
    msg3 = _mm_sha256msg1_epu32(msg3, msg0);

    msg = _mm_add_epi32(msg1, _mm_set_epi64x(0x682e6ff35b9cca4fLL, 0x4ed8aa4a391c0cb3LL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg1, msg0, 4);
    msg2 = _mm_add_epi32(msg2, tmp);
    msg2 = _mm_sha256msg2_epu32(msg2, msg1);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

    msg = _mm_add_epi32(msg2, _mm_set_epi64x(0x8cc7020884c87814LL, 0x78a5636f748f82eeLL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    tmp = _mm_alignr_epi8(msg2, msg1, 4);
    msg3 = _mm_add_epi32(msg3, tmp);
    msg3 = _mm_sha256msg2_epu32(msg3, msg2);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

    msg = _mm_add_epi32(msg3, _mm_set_epi64x(0xc67178f2bef9a3f7LL, 0xa4506ceb90befffaLL));
    state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
    msg = _mm_shuffle_epi32(msg, 0x0E);
    state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

    state0 = _mm_add_epi32(state0, abef_save);
    state1 = _mm_add_epi32(state1, cdgh_save);

    tmp = _mm_shuffle_epi32(state0, 0x1B);
    state1 = _mm_shuffle_epi32(state1, 0xB1);
    state0 = _mm_blend_epi16(tmp, state1, 0xF0);
    state1 = _mm_alignr_epi8(state1, tmp, 8);

    _mm_storeu_si128((__m128i*)&state[0], state0);
    _mm_storeu_si128((__m128i*)&state[4], state1);
}
#endif

static inline uint32_t jig_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
}

void jig_simd_sha256_compress(uint32_t h[8], const uint8_t* block, size_t blen) {
    if (blen < 64) abort();
#if JIG_X86_SIMD
    if (jig_x86_has_shani()) {
        jig_simd_sha256_compress_shani(h, block);
        return;
    }
#endif
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)block[i * 4] << 24) |
               ((uint32_t)block[i * 4 + 1] << 16) |
               ((uint32_t)block[i * 4 + 2] << 8) |
               (uint32_t)block[i * 4 + 3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = jig_rotr32(w[i - 15], 7) ^ jig_rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = jig_rotr32(w[i - 2], 17) ^ jig_rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
    uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = jig_rotr32(e, 6) ^ jig_rotr32(e, 11) ^ jig_rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = hh + S1 + ch + g_jig_sha256_k[i] + w[i];
        uint32_t S0 = jig_rotr32(a, 2) ^ jig_rotr32(a, 13) ^ jig_rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        hh = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}


/* === L3 Native x86-64 Generational Arena Runtime === */
typedef struct {
    uint8_t* slots;
    uint32_t* free_list;
    size_t len;
    size_t cap;
    size_t free_len;
    size_t free_cap;
    size_t live;
} JigL3Arena;

uint64_t jig_l3_arena_alloc(JigL3Arena* a, size_t elem_size, const void* val_ptr) {
    if (!a || elem_size == 0) return 0;
    size_t stride = 8 + elem_size;
    uint32_t idx = 0;
    if (a->free_len > 0) {
        idx = a->free_list[--a->free_len];
        uint8_t* s = a->slots + (size_t)idx * stride;
        uint32_t gen = 0;
        memcpy(&gen, s, 4);
        gen++;
        if (gen == 0) gen = 1;
        uint32_t alive = 1;
        memcpy(s, &gen, 4);
        memcpy(s + 4, &alive, 4);
        if (val_ptr) memcpy(s + 8, val_ptr, elem_size);
        else memset(s + 8, 0, elem_size);
        a->live++;
        return (((uint64_t)gen) << 32) | (uint64_t)idx;
    }
    if (a->len == a->cap) {
        size_t nc = a->cap ? a->cap * 2 : 16;
        uint8_t* ns = (uint8_t*)realloc(a->slots, nc * stride);
        if (!ns) return 0;
        a->slots = ns;
        a->cap = nc;
    }
    idx = (uint32_t)a->len++;
    uint8_t* s = a->slots + (size_t)idx * stride;
    uint32_t gen = 1;
    uint32_t alive = 1;
    memcpy(s, &gen, 4);
    memcpy(s + 4, &alive, 4);
    if (val_ptr) memcpy(s + 8, val_ptr, elem_size);
    else memset(s + 8, 0, elem_size);
    a->live++;
    return (((uint64_t)gen) << 32) | (uint64_t)idx;
}

int64_t jig_l3_arena_get(const JigL3Arena* a, size_t elem_size, uint64_t handle, void* out_ptr) {
    if (!a || handle == 0 || elem_size == 0) {
        if (out_ptr && elem_size > 0) memset(out_ptr, 0, elem_size);
        return 0;
    }
    uint32_t idx = (uint32_t)(handle & 0xFFFFFFFFULL);
    uint32_t gen = (uint32_t)(handle >> 32);
    if ((size_t)idx < a->len) {
        size_t stride = 8 + elem_size;
        const uint8_t* s = a->slots + (size_t)idx * stride;
        uint32_t sgen = 0, alive = 0;
        memcpy(&sgen, s, 4);
        memcpy(&alive, s + 4, 4);
        if (alive && sgen == gen) {
            if (out_ptr) memcpy(out_ptr, s + 8, elem_size);
            return 1;
        }
    }
    if (out_ptr) memset(out_ptr, 0, elem_size);
    return 0;
}

int64_t jig_l3_arena_set(JigL3Arena* a, size_t elem_size, uint64_t handle, const void* val_ptr) {
    if (!a || handle == 0 || elem_size == 0) return 0;
    uint32_t idx = (uint32_t)(handle & 0xFFFFFFFFULL);
    uint32_t gen = (uint32_t)(handle >> 32);
    if ((size_t)idx < a->len) {
        size_t stride = 8 + elem_size;
        uint8_t* s = a->slots + (size_t)idx * stride;
        uint32_t sgen = 0, alive = 0;
        memcpy(&sgen, s, 4);
        memcpy(&alive, s + 4, 4);
        if (alive && sgen == gen) {
            if (val_ptr) memcpy(s + 8, val_ptr, elem_size);
            return 1;
        }
    }
    return 0;
}

int64_t jig_l3_arena_remove(JigL3Arena* a, size_t elem_size, uint64_t handle) {
    if (!a || handle == 0 || elem_size == 0) return 0;
    uint32_t idx = (uint32_t)(handle & 0xFFFFFFFFULL);
    uint32_t gen = (uint32_t)(handle >> 32);
    if ((size_t)idx < a->len) {
        size_t stride = 8 + elem_size;
        uint8_t* s = a->slots + (size_t)idx * stride;
        uint32_t sgen = 0, alive = 0;
        memcpy(&sgen, s, 4);
        memcpy(&alive, s + 4, 4);
        if (alive && sgen == gen) {
            alive = 0;
            sgen++;
            if (sgen == 0) sgen = 1;
            memcpy(s, &sgen, 4);
            memcpy(s + 4, &alive, 4);
            if (a->free_len == a->free_cap) {
                size_t nfc = a->free_cap ? a->free_cap * 2 : 16;
                uint32_t* nf = (uint32_t*)realloc(a->free_list, nfc * sizeof(uint32_t));
                if (nf) { a->free_list = nf; a->free_cap = nfc; }
            }
            if (a->free_len < a->free_cap) a->free_list[a->free_len++] = idx;
            if (a->live > 0) a->live--;
            return 1;
        }
    }
    return 0;
}

void jig_l3_arena_deinit(JigL3Arena* a) {
    if (!a) return;
    free(a->slots);
    free(a->free_list);
    memset(a, 0, sizeof(JigL3Arena));
}

void jig_l3_write_stdout(const uint8_t* ptr, size_t len) {
    if (ptr && len > 0) { fwrite(ptr, 1, len, stdout); fflush(stdout); }
}
