#!/bin/sh
# Debian 构建镜像直接编译项目使用的原生子模块，使用同一份 Skynet Lua 头文件和解释器。
set -eu
cd /opt/skynet/server/server_template/3rd/luaposix
lua_dir=../skynet/3rd/lua
set -- luaposix-*.rockspec
test "$#" = 1 && test -f "$1" || exit 1
release=${1#luaposix-}
release=${release%-*.rockspec}
dest=/opt/posix/posix
mkdir -p "$dest/sys"

build() {
    module=$1
    shift
    cc -O2 -fPIC -shared -DNDEBUG -D_FORTIFY_SOURCE=2 -D_DEFAULT_SOURCE \
        -D_POSIX_C_SOURCE=200809L -D_XOPEN_SOURCE=700 '-DPACKAGE="luaposix"' "-DVERSION=\"$release\"" \
        -Iext/include -I"$lua_dir" "ext/posix/$module.c" "$@" -o "$dest/$module.so"
}

# 与上游 rockspec 在 Debian/glibc 上的接口对应。缺失的头文件或符号在编译、加载时报告。
for module in errno poll signal stdio stdlib sys/wait; do build "$module"; done
build fcntl -DHAVE_POSIX_FADVISE
build sys/socket -DHAVE_NET_IF_H -DHAVE_LINUX_NETLINK_H -DHAVE_LINUX_IF_PACKET_H
build sys/stat -DHAVE_FUTIMENS -DHAVE_UTIMENSAT -DHAVE_STAT_ST_MTIM
build termio -DHAVE_TERMIOS_H -DHAVE_WS_XPIXEL -DHAVE_WS_YPIXEL
build time -DHAVE_CLOCK_GETTIME -DHAVE_TM_GMTOFF -DHAVE_TM_ZONE
build unistd -DHAVE_FDATASYNC -DHAVE_DECL_FDATASYNC -DHAVE_GETHOSTID -DHAVE_SETGROUPS \
    -DHAVE_CRYPT -DHAVE_CRYPT_H -lcrypt

LUA_CPATH='/opt/posix/?.so' LUAPOSIX_RELEASE="$release" "$lua_dir/lua" - <<'LUA'
for _, name in ipairs({"errno", "fcntl", "poll", "signal", "stdio", "stdlib", "sys.socket", "sys.stat",
                       "sys.wait", "termio", "time", "unistd"}) do
    local module = require("posix." .. name)
    assert(module.version:match("luaposix (.+)$") == os.getenv("LUAPOSIX_RELEASE"), name)
end
local socket = require("posix.sys.socket")
assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
LUA
