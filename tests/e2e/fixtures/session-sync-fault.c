#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif

static _Atomic int fired;

static int real_sync(int fd) {
#ifdef __APPLE__
    return fsync(fd);
#else
    int (*next)(int) = dlsym(RTLD_NEXT, "fsync");
    if (next) return next(fd);
    errno = EIO;
    return -1;
#endif
}

/* Durable conversation pins can put the request far beyond the final 16 KiB.
 * Match the whole log with fixed scratch, retaining matches across chunks. */
static int contains_match(int fd, off_t length, const char *match) {
    char buffer[16384];
    size_t match_bytes = strlen(match), matched = 0;
    if (!match_bytes) return 1;
    for (off_t offset = 0; offset < length;) {
        off_t remaining = length - offset;
        size_t count = remaining < (off_t)sizeof(buffer) ? (size_t)remaining : sizeof(buffer);
        ssize_t got = pread(fd, buffer, count, offset);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return 0;
        for (ssize_t i = 0; i < got; ++i) {
            while (matched && match[matched] != buffer[i]) {
                size_t prefix = matched - 1;
                while (prefix && memcmp(match, match + matched - prefix, prefix)) --prefix;
                matched = prefix;
            }
            if (match[matched] == buffer[i]) ++matched;
            if (matched == match_bytes) return 1;
        }
        offset += got;
    }
    return 0;
}

static int injected_sync(int fd) {
    const char *target = getenv("SESSION_SYNC_FAULT_TARGET");
    const char *arm = getenv("SESSION_SYNC_FAULT_ARM");
    const char *record = getenv("SESSION_SYNC_FAULT_RECORD");
    const char *match = getenv("SESSION_SYNC_FAULT_MATCH");
    char actual[PATH_MAX], expected[PATH_MAX];
    if (!target || !arm || !record || !match || access(arm, F_OK) || !realpath(target, expected)) return real_sync(fd);
#ifdef __APPLE__
    if (fcntl(fd, F_GETPATH, actual)) return real_sync(fd);
#else
    char link[64];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t path_bytes = readlink(link, actual, sizeof(actual) - 1);
    if (path_bytes < 0 || (size_t)path_bytes >= sizeof(actual) - 1) return real_sync(fd);
    actual[path_bytes] = 0;
#endif
    if (strcmp(actual, expected)) return real_sync(fd);
    struct stat state;
    if (fstat(fd, &state) || !S_ISREG(state.st_mode)) return real_sync(fd);
    if (!atomic_load(&fired) && !contains_match(fd, state.st_size, match)) return real_sync(fd);
    int hit = atomic_fetch_add(&fired, 1) + 1;
    int log = open(record, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (log >= 0) {
        dprintf(log, "hit=%d target=%s\n", hit, actual);
        close(log);
    }
    errno = EIO;
    return -1;
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; }
binding = { (const void *)injected_sync, (const void *)fsync };
#else
int fsync(int fd) { return injected_sync(fd); }
#endif
