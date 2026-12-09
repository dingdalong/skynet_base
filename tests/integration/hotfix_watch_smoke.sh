#!/bin/sh
set -eu

template_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
temp_dir=$(mktemp -d)
project="$temp_dir/server/project"
template="$temp_dir/server/server_template"
node_pid=
peer_pid=
node_log="$temp_dir/node.log"
peer_log="$temp_dir/peer.log"
conflict_log="$temp_dir/conflict.log"
port=${HOTFIX_WATCH_CONTROL_PORT:-18009}
peer_port=$((port + 1))

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$conflict_log" "$node_log" "$peer_log"; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    for pid in "$node_pid" "$peer_pid"; do
        if [ -n "$pid" ]; then
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

wait_file() {
    target_pid=$1
    target_file=$2
    attempt=0
    until [ -f "$target_file" ]; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 100 ] || ! kill -0 "$target_pid" 2>/dev/null; then
            printf '等待节点写出 %s 超时\n' "$target_file" >&2
            exit 1
        fi
        sleep 0.1
    done
}

mkdir -p "$template" "$project/etc" "$project/src/lualib" "$project/src/service/watch_worker" \
    "$temp_dir/ctrl-main" "$temp_dir/ctrl-peer"
ln -s "$template_dir/../../common" "$temp_dir/common"
cp -R "$template_dir/src" "$template/src"
for entry in 3rd luaclib bin etc deploy; do
    ln -s "$template_dir/$entry" "$template/$entry"
done

cat >"$project/etc/config" <<'EOF'
base_root = "../server_template/"
extra_lua_path = "../../common/enum/?.lua;"
thread = 2
include "../../server_template/etc/config.path"
EOF

cat >"$project/src/lualib/watch_helper.lua" <<'EOF'
local M = {}

function M.tag()
    return "HELPER_V1"
end

return M
EOF

cat >"$project/src/service/watch_worker/init.lua" <<'EOF'
local class = require("class")
local watch_helper = require("watch_helper")

local Worker = class()
Worker.commands = { call = true }

function Worker:ctor()
    self.count = 0
end

function Worker:init()
end

function Worker:call()
    self.count = self.count + 1
    return string.format("count=%d worker=%s helper=%s", self.count, "WORKER_V1", watch_helper.tag())
end

function Worker:close()
end

return Worker
EOF

cat >"$project/src/main.lua" <<'EOF'
package.loaded["etc.cfg"] = {
    runtime = {
        control_dir = os.getenv("NODE_CONTROL_DIR") or "/tmp",
        debug_console_port = tonumber(os.getenv("SKYNET_DEBUG_CONSOLE_PORT") or ""),
        base_root = "../server_template/",
    },
}
local node = require("node")

node.init(function(instance)
    instance:launch("watch_worker", 2)
end)
EOF

# 1. 验证构建期 check_modules.lua 拦截项目与底座模块名冲突
mkdir -p "$project/src/lualib/network"
printf 'return {}\n' >"$project/src/lualib/network/nodes.lua"
conflict_status=0
(cd "$project" && ../server_template/bin/lua ../server_template/deploy/check_modules.lua) \
    >"$conflict_log" 2>&1 || conflict_status=$?
if [ "$conflict_status" -eq 0 ]; then
    printf '%s\n' "模块名冲突时 check_modules.lua 必须报错" >&2
    exit 1
fi
grep -Fq "模块名冲突" "$conflict_log" || {
    printf '%s\n' "缺少模块名冲突报错信息" >&2
    exit 1
}
rm -rf "$project/src/lualib/network"
(cd "$project" && ../server_template/bin/lua ../server_template/deploy/check_modules.lua)

# 2. 同容器启动两个使用独立 NODE_CONTROL_DIR 的节点，验证热修全路径与控制目录隔离
(cd "$project" && NODE_CONTROL_DIR="$temp_dir/ctrl-main" SKYNET_DEBUG_CONSOLE_PORT="$port" \
    ../server_template/3rd/skynet/skynet etc/config) >"$node_log" 2>&1 &
node_pid=$!
(cd "$project" && NODE_CONTROL_DIR="$temp_dir/ctrl-peer" SKYNET_DEBUG_CONSOLE_PORT="$peer_port" \
    ../server_template/3rd/skynet/skynet etc/config) >"$peer_log" 2>&1 &
peer_pid=$!

wait_file "$node_pid" "$temp_dir/ctrl-main/skynet-ready"
wait_file "$peer_pid" "$temp_dir/ctrl-peer/skynet-ready"

output=$(
    cd "$template_dir"
    HOTFIX_WATCH_PROJECT_ROOT="$project" \
    HOTFIX_WATCH_BASE_ROOT="$template" \
    HOTFIX_WATCH_CONTROL_DIR="$temp_dir/ctrl-main" \
    HOTFIX_WATCH_LOG="$node_log" \
    HOTFIX_WATCH_CONTROL_PORT="$port" \
        3rd/skynet/skynet tests/integration/hotfix_watch_probe.config 2>&1
) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q HOTFIX_WATCH_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}

# 停止主节点只影响 ctrl-main，不干扰使用 ctrl-peer 的另一个节点
touch "$temp_dir/ctrl-main/skynet-stop"
status=0
wait "$node_pid" || status=$?
node_pid=
if [ "$status" -ne 0 ]; then
    printf '主节点关服退出码异常: %s\n' "$status" >&2
    exit 1
fi
kill -0 "$peer_pid" 2>/dev/null || {
    printf '%s\n' "停止主节点误影响了独立控制目录的伴随节点" >&2
    exit 1
}
"$template_dir/deploy/console.sh" status "$peer_port" >/dev/null

touch "$temp_dir/ctrl-peer/skynet-stop"
peer_status=0
wait "$peer_pid" || peer_status=$?
peer_pid=
if [ "$peer_status" -ne 0 ]; then
    printf '伴随节点关服退出码异常: %s\n' "$peer_status" >&2
    exit 1
fi
printf '%s\n' '构建期模块冲突校验、请求文件热修（成功/预检拦截/运行失败回滚）与多节点控制目录隔离测试通过'
