#define _POSIX_C_SOURCE 200809L

#include <archive.h>
#include <archive_entry.h>
#include <errno.h>
#include <fcntl.h>
#include <lauxlib.h>
#include <lua.h>
#include <poll.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define STREAM_CHUNK_SIZE 65536
#define MAX_STDERR_BYTES 65536

typedef struct {
    int out_fd;
    int err_fd;
    int err_eof;
    int64_t deadline_ms;
    int timed_out;
    char buf[STREAM_CHUNK_SIZE];
    char err_buf[MAX_STDERR_BYTES];
    size_t err_len;
} StreamState;

typedef struct {
    struct archive *reader;
    la_int64_t remaining;
    StreamState stream;
} ArchiveReader;

static const char *const archive_type = "skynet.agent-archive";

static int set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0)
        return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void drain_stderr(StreamState *st) {
    if (st->err_fd < 0 || st->err_eof)
        return;
    for (;;) {
        char tmp[4096];
        ssize_t n = read(st->err_fd, tmp, sizeof(tmp));
        if (n > 0) {
            if (st->err_len < sizeof(st->err_buf)) {
                size_t take = (size_t)n;
                if (take > sizeof(st->err_buf) - st->err_len)
                    take = sizeof(st->err_buf) - st->err_len;
                memcpy(st->err_buf + st->err_len, tmp, take);
                st->err_len += take;
            }
        } else if (n == 0) {
            st->err_eof = 1;
            return;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return;
        } else {
            st->err_eof = 1;
            return;
        }
    }
}

static la_ssize_t stream_read_cb(struct archive *a, void *client_data, const void **buffer) {
    StreamState *st = (StreamState *)client_data;
    *buffer = st->buf;
    for (;;) {
        int64_t remaining = st->deadline_ms - monotonic_ms();
        if (remaining <= 0) {
            st->timed_out = 1;
            archive_set_error(a, ETIMEDOUT, "archive stream timeout");
            return -1;
        }
        struct pollfd pfds[2];
        nfds_t nfds = 1;
        pfds[0].fd = st->out_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (st->err_fd >= 0 && !st->err_eof) {
            pfds[1].fd = st->err_fd;
            pfds[1].events = POLLIN;
            pfds[1].revents = 0;
            nfds = 2;
        }
        int wait_ms = remaining < 50 ? (int)remaining : 50;
        int ready = poll(pfds, nfds, wait_ms);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            archive_set_error(a, errno, "poll failed");
            return -1;
        }
        if (ready == 0)
            continue;
        if (nfds == 2 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)))
            drain_stderr(st);
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(st->out_fd, st->buf, sizeof(st->buf));
            if (n > 0)
                return (la_ssize_t)n;
            if (n == 0) {
                drain_stderr(st);
                return 0;
            }
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            archive_set_error(a, errno, "read failed");
            return -1;
        }
    }
}

static ArchiveReader *check(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    if (!pkg->reader)
        luaL_error(L, "归档已关闭");
    return pkg;
}

static int close_archive(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    if (pkg->reader) {
        archive_read_free(pkg->reader);
        pkg->reader = NULL;
    }
    return 0;
}

static int next_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    struct archive_entry *entry = NULL;
    if (pkg->remaining > 0)
        return luaL_error(L, "上一归档条目未读完");
    int status = archive_read_next_header(pkg->reader, &entry);
    if (status == ARCHIVE_EOF)
        return 0;
    if (status != ARCHIVE_OK && status != ARCHIVE_WARN) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "归档条目损坏: %s", archive_error_string(pkg->reader));
    }
    const char *path = archive_entry_pathname(entry);
    unsigned int type = archive_entry_filetype(entry);
    la_int64_t size = archive_entry_size(entry);
    int has_link = archive_entry_hardlink(entry) != NULL || archive_entry_symlink(entry) != NULL;
    int has_sparse = archive_entry_sparse_count(entry) > 0;
    int size_ok = archive_entry_size_is_set(entry) && size >= 0;

    const char *kind = "other";
    if (path && !has_link && !has_sparse && size_ok) {
        if (type == AE_IFREG) {
            kind = "file";
            pkg->remaining = size;
        } else if (type == AE_IFDIR && size == 0) {
            kind = "dir";
        }
    }
    lua_pushstring(L, path ? path : "");
    lua_pushstring(L, kind);
    lua_pushinteger(L, size_ok ? size : 0);
    return 3;
}

static int read_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    lua_Integer limit = luaL_checkinteger(L, 2);
    char buffer[STREAM_CHUNK_SIZE];
    if (limit < 1 || limit > (lua_Integer)sizeof(buffer))
        return luaL_argerror(L, 2, "归档读取量无效");
    if (limit > pkg->remaining)
        limit = pkg->remaining;
    if (limit == 0) {
        lua_pushliteral(L, "");
        return 1;
    }
    la_ssize_t n = archive_read_data(pkg->reader, buffer, (size_t)limit);
    if (n <= 0 || n > limit) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "归档条目提前结束");
    }
    pkg->remaining -= n;
    lua_pushlstring(L, buffer, (size_t)n);
    return 1;
}

static int skip_entry(lua_State *L) {
    ArchiveReader *pkg = check(L);
    int status = archive_read_data_skip(pkg->reader);
    pkg->remaining = 0;
    if (status != ARCHIVE_OK && status != ARCHIVE_WARN) {
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        return luaL_error(L, "跳过归档条目失败: %s", archive_error_string(pkg->reader));
    }
    return 0;
}

static int get_stderr(lua_State *L) {
    ArchiveReader *pkg = luaL_checkudata(L, 1, archive_type);
    lua_pushlstring(L, pkg->stream.err_buf, pkg->stream.err_len);
    return 1;
}

static ArchiveReader *alloc_reader(lua_State *L) {
    ArchiveReader *pkg = lua_newuserdatauv(L, sizeof(*pkg), 0);
    memset(pkg, 0, sizeof(*pkg));
    pkg->stream.out_fd = -1;
    pkg->stream.err_fd = -1;
    pkg->reader = archive_read_new();
    luaL_setmetatable(L, archive_type);
    if (!pkg->reader
        || archive_read_support_format_tar(pkg->reader) != ARCHIVE_OK
        || archive_read_support_format_empty(pkg->reader) != ARCHIVE_OK)
        luaL_error(L, "无法初始化归档读取器");
    return pkg;
}

static int open_file(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    ArchiveReader *pkg = alloc_reader(L);
    if (archive_read_open_filename(pkg->reader, path, STREAM_CHUNK_SIZE) != ARCHIVE_OK)
        return luaL_error(L, "无法读取归档文件: %s", archive_error_string(pkg->reader));
    return 1;
}

static int open_fd(lua_State *L) {
    int out_fd = (int)luaL_checkinteger(L, 1);
    int err_fd = (int)luaL_optinteger(L, 2, -1);
    lua_Integer timeout_ms = luaL_optinteger(L, 3, 45000);
    luaL_argcheck(L, out_fd >= 0, 1, "invalid stdout fd");
    luaL_argcheck(L, timeout_ms > 0, 3, "invalid timeout_ms");
    if (set_nonblocking(out_fd) < 0 || (err_fd >= 0 && set_nonblocking(err_fd) < 0))
        return luaL_error(L, "无法设置归档流非阻塞: %s", strerror(errno));
    ArchiveReader *pkg = alloc_reader(L);
    pkg->stream.out_fd = out_fd;
    pkg->stream.err_fd = err_fd;
    pkg->stream.deadline_ms = monotonic_ms() + (int64_t)timeout_ms;
    if (archive_read_open2(pkg->reader, &pkg->stream, NULL, stream_read_cb, NULL, NULL) != ARCHIVE_OK) {
        drain_stderr(&pkg->stream);
        if (pkg->stream.timed_out)
            return luaL_error(L, "归档流读取超时");
        if (pkg->stream.err_len > 0) {
            return luaL_error(
                L,
                "无法打开归档流: %s (%.*s)",
                archive_error_string(pkg->reader),
                (int)pkg->stream.err_len,
                pkg->stream.err_buf
            );
        }
        return luaL_error(L, "无法打开归档流: %s", archive_error_string(pkg->reader));
    }
    return 1;
}

LUAMOD_API int luaopen_agent_archive(lua_State *L) {
    luaL_newmetatable(L, archive_type);
    lua_pushvalue(L, -1);
    lua_setfield(L, -2, "__index");
    const luaL_Reg methods[] = {
        {"next", next_entry},
        {"read", read_entry},
        {"skip", skip_entry},
        {"stderr", get_stderr},
        {"__close", close_archive},
        {"__gc", close_archive},
        {NULL, NULL},
    };
    luaL_setfuncs(L, methods, 0);
    lua_pop(L, 1);

    const luaL_Reg api[] = {
        {"open_file", open_file},
        {"open_fd", open_fd},
        {NULL, NULL},
    };
    luaL_newlib(L, api);
    return 1;
}
