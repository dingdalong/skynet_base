#!/bin/sh
set -eu

base_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
temp_dir=$(mktemp -d)
base="$temp_dir/server/skynet_base"
app_node="$temp_dir/server/app_node"
app_pid=
app_log="$temp_dir/app_node.log"
console_port=${CONSOLE_TEST_PORT:-18035}
console_bin="$base_dir/3rd/skynet-console/bin/skynet-console"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ] && [ -f "$app_log" ]; then
        cat "$app_log" >&2
    fi
    if [ -n "$app_pid" ]; then
        kill -KILL "$app_pid" 2>/dev/null || true
        wait "$app_pid" 2>/dev/null || true
    fi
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

mkdir -p "$base" "$temp_dir/ctrl-app" \
    "$app_node/etc/cfg" "$app_node/src/service/console_worker"

for entry in 3rd luaclib bin etc deploy src tests; do
    ln -s "$base_dir/$entry" "$base/$entry"
done

cat >"$app_node/etc/config" <<'EOF'
base_root = "../skynet_base/"
thread = 2
include "../../skynet_base/etc/config.path"
EOF

cat >"$app_node/etc/cfg/common.lua" <<EOF
local loader = require("config.loader")
local defaults = loader.defaults()
defaults.cluster = {
    auth = "none",
}
defaults.runtime.debug_console_port = ${console_port}
return defaults
EOF

cat >"$app_node/etc/cfg/init.lua" <<'EOF'
return require("config.loader").load()
EOF

cat >"$app_node/src/service/console_worker/init.lua" <<'EOF'
local class = require("class")
local skynet = require("skynet")

local ConsoleWorker = class()
ConsoleWorker.commands = {
    ping = true,
}

function ConsoleWorker:ctor()
    self.count = 0
end

function ConsoleWorker:init()
    skynet.info_func(function(tag)
        return { role = "console_worker", tag = tag or "default", count = self.count }
    end)
    skynet.fork(function()
        while true do
            self.count = self.count + 1
            skynet.sleep(20)
        end
    end)
end

function ConsoleWorker:ping(_, payload)
    self.count = self.count + 1
    return "pong:" .. tostring(payload)
end

return ConsoleWorker
EOF

cat >"$app_node/src/main.lua" <<'EOF'
local node = require("node")

node.init(function(instance)
    instance:launch("console_worker", 1, nil, ".console_worker")
end)
EOF

(cd "$app_node" && NODE_CONTROL_DIR="$temp_dir/ctrl-app" \
    ../skynet_base/3rd/skynet/skynet etc/config) >"$app_log" 2>&1 &
app_pid=$!

wait_file "$app_pid" "$temp_dir/ctrl-app/skynet-ready"

# 1. list：能解析 .main 与 .console_worker 注册名
out_list=$("$console_bin" -p "$console_port" list)
printf '%s\n' "$out_list" | grep -q '\.main'
printf '%s\n' "$out_list" | grep -q '\.console_worker'

# 2. 环境变量默认端口 SKYNET_DEBUG_CONSOLE_PORT
out_env=$(SKYNET_DEBUG_CONSOLE_PORT="$console_port" "$console_bin" help)
printf '%s\n' "$out_env" | grep -q 'diagnose'

# 3. top：两次 STAT 采样、输出 CPU%/MSG/s/MQLEN/TASK/LUA_MEM
out_top=$("$console_bin" -p "$console_port" top cpu 0.2)
printf '%s\n' "$out_top" | grep -q 'CPU%'
printf '%s\n' "$out_top" | grep -q '\.console_worker'
printf '%s\n' "$out_top" | grep -q 'ok'

# 4. stat / mem / gc / cmem / netstat / ping / info / task
out_stat=$("$console_bin" -p "$console_port" stat)
printf '%s\n' "$out_stat" | grep -q '\.console_worker'

out_mem=$("$console_bin" -p "$console_port" mem)
printf '%s\n' "$out_mem" | grep -q 'total_lua_mem='

out_gc=$("$console_bin" -p "$console_port" gc)
printf '%s\n' "$out_gc" | grep -q 'total_lua_mem='

out_cmem=$("$console_bin" -p "$console_port" cmem)
printf '%s\n' "$out_cmem" | grep -q 'process_rss='

out_net=$("$console_bin" -p "$console_port" netstat)
printf '%s\n' "$out_net" | grep -q 'sockets='

out_ping=$("$console_bin" -p "$console_port" ping .console_worker)
printf '%s\n' "$out_ping" | grep -q 'pong '

out_info=$("$console_bin" -p "$console_port" info .console_worker check)
printf '%s\n' "$out_info" | grep -q 'role=console_worker'

out_task=$("$console_bin" -p "$console_port" task .console_worker)
printf '%s\n' "$out_task" | grep -q '\.console_worker'

# 5. diagnose：完整工单诊断报告
out_diag=$("$console_bin" -p "$console_port" diagnose 0.2)
printf '%s\n' "$out_diag" | grep -q 'SKYNET DIAGNOSE REPORT'
printf '%s\n' "$out_diag" | grep -q '1. TOP SNAPSHOT'
printf '%s\n' "$out_diag" | grep -q '2. SUSPECT SERVICES'
printf '%s\n' "$out_diag" | grep -q '3. PROCESS MEMORY'
printf '%s\n' "$out_diag" | grep -q '4. NETWORK SUMMARY'

# 6. call .main "status" 与业务调用
out_status=$("$console_bin" -p "$console_port" 'call .main "status"')
printf '%s\n' "$out_status" | grep -q '\.console_worker .* ready'

out_call=$("$console_bin" -p "$console_port" 'call .console_worker "ping", "hello"')
printf '%s\n' "$out_call" | grep -q 'pong:hello'

# 7. 不提供 kill 命令、未知命令与未监听端口均返回非 0
if "$console_bin" -p "$console_port" kill .console_worker 2>/dev/null; then
    printf '%s\n' 'skynet-console 不应提供 kill 命令' >&2
    exit 1
fi
if "$console_bin" -p "$console_port" nonexistent_cmd 2>/dev/null; then
    printf '%s\n' '未知命令应返回非 0 退出码' >&2
    exit 1
fi
if "$console_bin" -p 1 list 2>/dev/null; then
    printf '%s\n' '连接失败应返回非 0 退出码' >&2
    exit 1
fi

# 8. REPL 模式与 deploy/console.sh 薄封装
out_repl=$(printf 'list\nquit\n' | "$console_bin" -p "$console_port")
printf '%s\n' "$out_repl" | grep -q '\.console_worker'

out_sh=$("$base_dir/deploy/console.sh" status "$console_port")
printf '%s\n' "$out_sh" | grep -q '\.console_worker .* ready'
printf '%s\n' "$out_sh" | grep -q '<CMD OK>'

out_stop=$("$base_dir/deploy/console.sh" stop "$console_port")
printf '%s\n' "$out_stop" | grep -q '<CMD OK>'

app_status=0
wait "$app_pid" || app_status=$?
app_pid=
if [ "$app_status" -ne 0 ]; then
    printf 'console 冒烟节点关服退出码异常: %s\n' "$app_status" >&2
    exit 1
fi

printf '%s\n' 'skynet-console 服务端与客户端全命令及 console.sh 集成冒烟通过'
