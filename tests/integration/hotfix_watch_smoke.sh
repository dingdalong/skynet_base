#!/bin/sh
set -eu

template_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
common_dir=$(CDPATH= cd -P "$template_dir/../../common" && pwd)
temp_dir=$(mktemp -d)
node_pid=
node_log="$temp_dir/node.log"
conflict_log="$temp_dir/conflict.log"
port=${HOTFIX_WATCH_CONTROL_PORT:-18009}

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        if [ -f "$conflict_log" ]; then
            cat "$conflict_log" >&2
        fi
        if [ -f "$node_log" ]; then
            cat "$node_log" >&2
        fi
    fi
    if [ -n "$node_pid" ]; then
        kill "$node_pid" 2>/dev/null || true
        wait "$node_pid" 2>/dev/null || true
    fi
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

mkdir -p "$temp_dir/template" "$temp_dir/project/etc" "$temp_dir/project/src/lualib" "$temp_dir/project/src/service/watch_worker"
cp -R "$template_dir/src" "$temp_dir/template/src"
ln -s "$template_dir/3rd" "$temp_dir/template/3rd"
ln -s "$template_dir/luaclib" "$temp_dir/template/luaclib"
ln -s "$template_dir/bin" "$temp_dir/template/bin"
ln -s "$template_dir/etc" "$temp_dir/template/etc"
ln -s "$template_dir/deploy" "$temp_dir/template/deploy"

cat >"$temp_dir/project/etc/config" <<EOF
root = "./"
template_root = "../template/"
common_root = "$common_dir/"
thread = 2
start = "main"
include "../../template/etc/config.path"
EOF

cat >"$temp_dir/project/src/lualib/watch_helper.lua" <<'EOF'
local M = {}

function M.tag()
    return "HELPER_V1"
end

return M
EOF

cat >"$temp_dir/project/src/service/watch_worker/init.lua" <<'EOF'
local class = require("class")
local watch_helper = require("watch_helper")

local Worker = class()
Worker.commands = { call = "call" }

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

cat >"$temp_dir/project/src/main.lua" <<EOF
package.loaded["etc.cfg"] = {
    channel = "develop",
    runtime = { control_port = $port, root = "./", template_root = "../template/" },
}
local node = require("node")

node.init(function(instance)
    instance:launch("watch_worker", 2)
end)
EOF

# 1. 验证项目与模板模块名冲突时节点启动失败
mkdir -p "$temp_dir/project/src/lualib/network"
printf 'return {}\n' >"$temp_dir/project/src/lualib/network/frame.lua"
conflict_status=0
(cd "$temp_dir/project" && ../template/3rd/skynet/skynet etc/config) >"$conflict_log" 2>&1 || conflict_status=$?
if [ "$conflict_status" -eq 0 ]; then
    printf '%s\n' "热修模块名冲突时节点必须启动失败" >&2
    exit 1
fi
grep -Fq "热修模块名冲突" "$conflict_log" || {
    printf '%s\n' "缺少模块名冲突报错日志" >&2
    exit 1
}
rm -rf "$temp_dir/project/src/lualib/network"

# 2. 启动双根监听节点并运行探针
(cd "$temp_dir/project" && ../template/3rd/skynet/skynet etc/config) >"$node_log" 2>&1 &
node_pid=$!

output=$(
    cd "$template_dir"
    HOTFIX_WATCH_PROJECT_ROOT="$temp_dir/project" \
    HOTFIX_WATCH_TEMPLATE_ROOT="$temp_dir/template" \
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

"$template_dir/deploy/console.sh" stop "$port" >/dev/null
status=0
wait "$node_pid" || status=$?
node_pid=
if [ "$status" -ne 0 ]; then
    printf 'hotfix_watch 节点关服退出码异常: %s\n' "$status" >&2
    exit 1
fi
printf '%s\n' '自动热修双根监听、冲突拒绝、预检查与失败恢复测试通过'
