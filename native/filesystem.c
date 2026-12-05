#include "agent_runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <lauxlib.h>
#include <lua.h>
#include <string.h>
#include <sys/stat.h>
static int real_path(lua_State *L) {
    char *value = ar_realpath(luaL_checkstring(L, 1));
    if (!value) {
        lua_pushnil(L);
        lua_pushstring(L, strerror(errno));
        return 2;
    }
    lua_pushstring(L, value);
    ar_free(value);
    return 1;
}
static int temporary_file(lua_State *L) {
    size_t n;
    const char *text = luaL_checklstring(L, 1, &n);
    char *value = ar_temporary_file(text, n);
    if (!value)
        return luaL_error(L, "temporary file: %s", strerror(errno));
    lua_pushstring(L, value);
    ar_free(value);
    return 1;
}
static int read_file(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_Integer limit = luaL_checkinteger(L, 2);
    luaL_argcheck(L, limit >= 0, 2, "invalid read limit");
    size_t n;
    char *value = ar_read_file(path, (size_t)limit, &n);
    if (!value)
        return luaL_error(L, "read file: %s", strerror(errno));
    lua_pushlstring(L, value, n);
    ar_free(value);
    return 1;
}
static int atomic_write(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    size_t n;
    const char *text = luaL_checklstring(L, 2, &n);
    if (ar_atomic_write(path, text, n, lua_toboolean(L, 3)))
        return luaL_error(L, "write file: %s", strerror(errno));
    lua_pushboolean(L, 1);
    return 1;
}
static int remove_file(lua_State *L) {
    if (ar_remove_file(luaL_checkstring(L, 1)))
        return luaL_error(L, "remove file: %s", strerror(errno));
    lua_pushboolean(L, 1);
    return 1;
}
static int make_directory_removable(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    struct stat entry;
    if (lstat(path, &entry) != 0)
        return luaL_error(L, "inspect directory: %s", strerror(errno));
    if (!S_ISDIR(entry.st_mode))
        return luaL_error(L, "not a directory");
    if (fchmodat(AT_FDCWD, path, S_IRWXU, AT_SYMLINK_NOFOLLOW) != 0)
        return luaL_error(L, "make directory removable: %s", strerror(errno));
    return 0;
}
static int apply_patch(lua_State *L) {
    char *result = ar_patch(luaL_checkstring(L, 1), luaL_checkstring(L, 2), 0);
    if (!result)
        return luaL_error(L, "patch: %s", strerror(errno));
    lua_pushstring(L, result);
    ar_free(result);
    return 1;
}
static int prepare_patch(lua_State *L) {
    char *result = ar_prepare_patch(luaL_checkstring(L, 1), luaL_checkstring(L, 2), 0);
    if (!result)
        return luaL_error(L, "patch: %s", strerror(errno));
    lua_pushstring(L, result);
    ar_free(result);
    return 1;
}
int luaopen_agent_filesystem(lua_State *L) {
    const luaL_Reg functions[] = {{"realpath", real_path},          {"temporary_file", temporary_file},
                                  {"read_file", read_file},         {"atomic_write", atomic_write},
                                  {"remove_file", remove_file},
                                  {"make_directory_removable", make_directory_removable},
                                  {"prepare_patch", prepare_patch}, {"apply_patch", apply_patch}, {NULL, NULL}};
    luaL_newlib(L, functions);
    return 1;
}
