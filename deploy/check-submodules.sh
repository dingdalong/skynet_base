#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

missing=0
for source in \
    3rd/skynet/skynet-src/skynet_start.c \
    3rd/lua-cjson/lua_cjson.c \
    3rd/lua-protobuf/pb.c \
    3rd/lfs/src/lfs.c \
    3rd/luautf8/lutf8lib.c \
    3rd/luaposix/ext/posix/unistd.c \
    3rd/skynet-console/service/skynet_console.lua
do
    if [ ! -f "$source" ]; then
        printf '缺少子模块源码：%s\n' "$source" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    printf '%s\n' '请补齐子模块，或在仓库根目录运行 git submodule update --init --recursive。' >&2
    exit 1
fi
