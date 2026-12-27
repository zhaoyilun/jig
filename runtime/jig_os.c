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
