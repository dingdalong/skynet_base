#!/bin/sh
set -eu

base_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
temp_dir=$(mktemp -d)
base="$temp_dir/server/skynet_base"
node_none="$temp_dir/server/node_none"
node_allow="$temp_dir/server/node_allow"
probe="$temp_dir/server/probe"
none_pid=
allow_pid=
none_log="$temp_dir/node_none.log"
allow_log="$temp_dir/node_allow.log"
port_none=${CLUSTER_AUTH_NONE_PORT:-18021}
port_allow=${CLUSTER_AUTH_ALLOW_PORT:-18022}

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$none_log" "$allow_log"; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    for pid in "$none_pid" "$allow_pid"; do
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

mkdir -p "$base" "$temp_dir/ctrl-none" "$temp_dir/ctrl-allow"
for entry in 3rd luaclib bin etc deploy src tests; do
    ln -s "$base_dir/$entry" "$base/$entry"
done

setup_server_node() {
    node_dir=$1
    auth_mode=$2
    listen_port=$3
    exposed_lua=$4
    mkdir -p "$node_dir/etc/cfg" "$node_dir/src/service/echo_worker"
    cat >"$node_dir/etc/config" <<'EOF'
base_root = "../skynet_base/"
thread = 2
include "../../skynet_base/etc/config.path"
EOF
    cat >"$node_dir/etc/cfg/common.lua" <<EOF
local loader = require("config.loader")
local defaults = loader.defaults()
defaults.cluster = {
    auth = "${auth_mode}",
    bind_host = "127.0.0.1",
    port = ${listen_port},${exposed_lua}
}
return defaults
EOF
    cat >"$node_dir/etc/cfg/init.lua" <<'EOF'
return require("config.loader").load()
EOF
    cat >"$node_dir/src/service/echo_worker/init.lua" <<'EOF'
local class = require("class")
local cluster = require("skynet.cluster")

local Worker = class()
Worker.commands = { ping = true, secret = true, echo_large = true }

function Worker:ctor()
end

function Worker:init()
    cluster.register("echo")
end

function Worker:ping(_, value)
    return "pong:" .. tostring(value)
end

function Worker:secret(_, value)
    return "secret:" .. tostring(value)
end

function Worker:echo_large(_, payload)
    return payload
end

return Worker
EOF
    cat >"$node_dir/src/main.lua" <<'EOF'
local node = require("node")
local nodes = require("network.nodes")

node.init(function(instance)
    instance:launch("echo_worker", 1, nil, ".echo")
    nodes.open()
end)
EOF
}

setup_server_node "$node_none" "none" "$port_none" ""
setup_server_node "$node_allow" "allowlist" "$port_allow" '
    exposed = {
        [".echo"] = {
            commands = {
                ping = true,
            },
        },
    },'

mkdir -p "$probe/etc/cfg"
cat >"$probe/etc/config" <<'EOF'
base_root = "../skynet_base/"
thread = 1
start = "cluster_auth_probe"
include "../../skynet_base/etc/config.path"
luaservice = base_root .. "tests/integration/?.lua;" .. luaservice
lua_path = base_root .. "tests/?.lua;" .. lua_path
EOF
cat >"$probe/etc/cfg/common.lua" <<'EOF'
local loader = require("config.loader")
local defaults = loader.defaults()
defaults.cluster = {
    auth = "none",
}
return defaults
EOF
cat >"$probe/etc/cfg/init.lua" <<'EOF'
return require("config.loader").load()
EOF

(cd "$node_none" && NODE_CONTROL_DIR="$temp_dir/ctrl-none" \
    ../skynet_base/3rd/skynet/skynet etc/config) >"$none_log" 2>&1 &
none_pid=$!
(cd "$node_allow" && NODE_CONTROL_DIR="$temp_dir/ctrl-allow" \
    ../skynet_base/3rd/skynet/skynet etc/config) >"$allow_log" 2>&1 &
allow_pid=$!

wait_file "$none_pid" "$temp_dir/ctrl-none/skynet-ready"
wait_file "$allow_pid" "$temp_dir/ctrl-allow/skynet-ready"

output=$(
    cd "$probe"
    CLUSTER_AUTH_NONE_PORT="$port_none" \
    CLUSTER_AUTH_ALLOW_PORT="$port_allow" \
        ../skynet_base/3rd/skynet/skynet etc/config 2>&1
) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q CLUSTER_AUTH_SMOKE_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -Fq "拒绝未经授权的跨节点调用" || {
    printf '%s\n' "probe 输出缺少 clusteragent 白名单拒绝记录" >&2
    printf '%s\n' "$output" >&2
    exit 1
}

touch "$temp_dir/ctrl-none/skynet-stop" "$temp_dir/ctrl-allow/skynet-stop"
none_status=0
wait "$none_pid" || none_status=$?
none_pid=
allow_status=0
wait "$allow_pid" || allow_status=$?
allow_pid=
if [ "$none_status" -ne 0 ] || [ "$allow_status" -ne 0 ]; then
    printf 'cluster.auth 冒烟节点关服退出码异常: none=%s allow=%s\n' "$none_status" "$allow_status" >&2
    exit 1
fi
printf '%s\n' '底座 cluster.auth（none 直通 + 大包 + reconnect 与 allowlist 白名单拦截）真实双节点集成冒烟通过'
