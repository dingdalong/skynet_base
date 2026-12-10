#!/bin/sh
set -eu

base_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
example_dir="$base_dir/examples/minimal/server"
temp_dir=$(mktemp -d)
base="$temp_dir/server/skynet_base"
node="$temp_dir/server/demo_node"
node_pid=
node_log="$temp_dir/node.log"
port=${EXAMPLE_SMOKE_PORT:-18025}

cleanup() {
    result=$?
    if [ "$result" -ne 0 ] && [ -f "$node_log" ]; then
        cat "$node_log" >&2
    fi
    if [ -n "$node_pid" ]; then
        kill -KILL "$node_pid" 2>/dev/null || true
        wait "$node_pid" 2>/dev/null || true
    fi
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

mkdir -p "$base" "$temp_dir/ctrl"
for entry in 3rd luaclib bin etc deploy src tests; do
    ln -s "$base_dir/$entry" "$base/$entry"
done
cp -R "$example_dir/domain_sdk" "$temp_dir/server/domain_sdk"
cp -R "$example_dir/demo_node" "$node"

# 1. 验证构建期三层模块冲突校验与 VERSION 盖章
(cd "$node" && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua)
(cd "$node" && sh ../skynet_base/deploy/stamp-version.sh VERSION)
grep -Eq '^0\.1\.0\+[0-9a-f]{12}$' "$node/VERSION" || {
    printf 'VERSION 盖章格式异常: %s\n' "$(cat "$node/VERSION")" >&2
    exit 1
}

# 2. 验证派生节点离线 Busted 单测链路
(
    cd "$node"
    lpath="$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_path);./tests/?.lua;./tests/?/init.lua;../skynet_base/tests/?.lua;../skynet_base/tests/?/init.lua"
    cpath="$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_cpath)"
    busted --lpath="$lpath" --cpath="$cpath" \
        --helper=../skynet_base/src/lualib/base/preload.lua tests/unit
)

# 3. 验证真实 Skynet 进程三层启动、配置覆盖、服务调用与优雅关服
(cd "$node" && NODE_CONTROL_DIR="$temp_dir/ctrl" SKYNET_DEBUG_CONSOLE_PORT="$port" \
    DEMO_GREETING_PREFIX="Hi" ../skynet_base/3rd/skynet/skynet etc/config) >"$node_log" 2>&1 &
node_pid=$!

attempt=0
until [ -f "$temp_dir/ctrl/skynet-ready" ]; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 100 ] || ! kill -0 "$node_pid" 2>/dev/null; then
        printf '%s\n' "最小起手示例节点未就绪" >&2
        exit 1
    fi
    sleep 0.1
done

"$base_dir/deploy/console.sh" status "$port" | grep -Fq ".hello_1" || {
    printf '%s\n' "console.sh status 未显示 .hello_1" >&2
    exit 1
}

body='call .hello_1 "greet","skynet"'
reply=$(printf 'POST / HTTP/1.0\r\nContent-Length: %s\r\n\r\n%s' "${#body}" "$body" \
    | nc -w 15 127.0.0.1 "$port")
printf '%s\n' "$reply" | grep -Fq "Hi, skynet!" || {
    printf '示例服务返回值异常:\n%s\n' "$reply" >&2
    exit 1
}

touch "$temp_dir/ctrl/skynet-stop"
status=0
wait "$node_pid" || status=$?
node_pid=
if [ "$status" -ne 0 ]; then
    printf '最小起手示例节点关服退出码异常: %s\n' "$status" >&2
    exit 1
fi
printf '%s\n' '最小三层起手骨架（check_modules / stamp-version / 单测 / 真实 Skynet 启停）验证通过'
