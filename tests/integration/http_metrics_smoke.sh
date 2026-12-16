#!/bin/sh
set -eu

base_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
temp_dir=$(mktemp -d)
base="$temp_dir/server/skynet_base"
app_node="$temp_dir/server/app_node"
probe="$temp_dir/server/probe"
app_pid=
app_log="$temp_dir/app_node.log"
http_port=${HTTP_METRICS_HTTP_PORT:-18031}
cluster_port=${HTTP_METRICS_CLUSTER_PORT:-18032}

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
    "$app_node/etc/cfg" "$app_node/src/service/ops_worker" "$app_node/src/service/http_ops" \
    "$probe/etc/cfg" "$probe/src/service/local_probe"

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
    bind_host = "127.0.0.1",
    port = ${cluster_port},
}
defaults.http = {
    host = "127.0.0.1",
    port = ${http_port},
}
return defaults
EOF

cat >"$app_node/etc/cfg/init.lua" <<'EOF'
return require("config.loader").load()
EOF

cat >"$app_node/src/service/ops_worker/init.lua" <<'EOF'
local class = require("class")
local skynet = require("skynet")
local cluster = require("skynet.cluster")
local Timer = require("helper.timer")
local EventBus = require("helper.event_bus")
local KeyedQueue = require("helper.keyed_queue")
local TokenBucket = require("helper.token_bucket")
local Metrics = require("helper.metrics")

local OpsWorker = class()
OpsWorker.commands = {
    work = true,
    notify = true,
    slow = true,
    ping_probe = true,
    get_state = true,
}

function OpsWorker:ctor()
    self.timer = nil
    self.bus = nil
    self.queue = nil
    self.bucket = nil
    self.timer_once = nil
    self.timer_ticks = 0
    self.events = 0
    self.notified = nil
    self.active_by_key = {}
    self.serial_overlaps = 0
    self.serial_completed = 0
    self.try_busy = false
    self.bucket_ok = false
    self.work_latency = Metrics.new_histogram()
end

function OpsWorker:init()
    self.timer = Timer:new()
    self.bus = EventBus:new()
    self.queue = KeyedQueue:new({ max_pending = 1 })
    self.bucket = TokenBucket:new(2, 0)

    self.bus:on("job_done", self, "on_job_done")
    self.timer:after(0.05, self, "on_timer_once", "boot")
    self.timer:every(0.05, self, "on_timer_tick")

    local a1 = self.bucket:allow(1)
    local a2 = self.bucket:allow(1)
    local a3 = self.bucket:allow(1)
    self.bucket_ok = (a1 == true and a2 == true and a3 == false)

    cluster.register("ops_worker")
end

function OpsWorker:on_timer_once(tag)
    self.timer_once = tag
end

function OpsWorker:on_timer_tick()
    self.timer_ticks = self.timer_ticks + 1
end

function OpsWorker:on_job_done()
    self.events = self.events + 1
end

function OpsWorker:work(_, key, value)
    -- 验证并发进入时 try_run 触发 max_pending 背压
    if self.queue:pending(key) >= 1 then
        local accepted, reason = self.queue:try_run(key, function()
            return "unexpected"
        end)
        if accepted == false and reason == "busy" then
            self.try_busy = true
        end
    end
    return self.queue:run(key, function()
        if self.active_by_key[key] then
            self.serial_overlaps = self.serial_overlaps + 1
        end
        self.active_by_key[key] = true
        skynet.sleep(15)
        self.active_by_key[key] = nil
        self.serial_completed = self.serial_completed + 1
        Metrics.observe(self.work_latency, 0.015)
        self.bus:emit("job_done", key, value)
        return "done:" .. tostring(value)
    end)
end

function OpsWorker:notify(_, tag, count)
    self.notified = tostring(tag) .. ":" .. tostring(count)
end

function OpsWorker:slow(_, ticks)
    skynet.sleep(ticks or 50)
    return "slow_done"
end

function OpsWorker:ping_probe(_, value)
    return "remote:" .. tostring(value)
end

function OpsWorker:get_state()
    return {
        timer_once = self.timer_once,
        timer_ticks = self.timer_ticks,
        events = self.events,
        notified = self.notified,
        serial_overlaps = self.serial_overlaps,
        serial_completed = self.serial_completed,
        try_busy = self.try_busy,
        bucket_ok = self.bucket_ok,
    }
end

function OpsWorker:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("demo_jobs_total", "counter", "Total demo jobs completed")
    reg:inc("demo_jobs_total", nil, self.serial_completed)
    reg:define("demo_timer_ticks", "gauge", "Total demo timer ticks observed")
    reg:set("demo_timer_ticks", nil, self.timer_ticks)
    reg:set_histogram("demo_work_duration_seconds", nil, self.work_latency, "Demo work latency")
    return reg
end

function OpsWorker:close()
    if self.timer then
        self.timer:close()
    end
    if self.bus then
        self.bus:clear()
    end
end

return OpsWorker
EOF

cat >"$app_node/src/service/http_ops/init.lua" <<'EOF'
local class = require("class")
local log = require("log")
local base_error = require("base_error")
local network_rpc = require("network.rpc")
local HttpRouter = require("helper.http_router")
local HttpServer = require("helper.http_server")
local Metrics = require("helper.metrics")

local HttpOps = class()
HttpOps.commands = {}

function HttpOps:ctor()
    self.server = nil
end

function HttpOps:init(params)
    local router = HttpRouter:new()
    router:get("/healthz", function()
        return HttpServer.json_response(200, { ok = true, level = log.get_level() })
    end)
    router:get("/metrics", function()
        local code, families = network_rpc.call(".main", "metrics")
        if code ~= base_error.succ or type(families) ~= "table" then
            return HttpServer.json_response(503, { error = "metrics_unavailable", code = code })
        end
        return HttpServer.text_response(200, Metrics.render(families), "text/plain; version=0.0.4; charset=utf-8")
    end)
    router:post("/log_level", function(req)
        local payload, err = HttpServer.decode_json(req.body)
        if type(payload) ~= "table" or type(payload.level) ~= "string" then
            return HttpServer.json_response(400, { error = err or "invalid_level" })
        end
        local code, summary = network_rpc.call(".main", "set_log_level", payload.level)
        if code ~= base_error.succ then
            return HttpServer.json_response(400, { error = "set_log_level_failed", code = code })
        end
        return HttpServer.json_response(200, summary)
    end)
    router:get("/items/:id", function(req)
        return HttpServer.json_response(200, {
            id = req.params.id,
            tag = req.query.tag,
            raw_url = req.raw_url,
        })
    end)
    router:post("/echo", function(req)
        return HttpServer.json_response(200, { size = #req.body })
    end)

    self.server = HttpServer:new({
        host = params.host,
        port = params.port,
        router = router,
        max_body_bytes = 64,
        read_timeout_sec = 5,
        max_connections = 16,
    })
    self.server:start()
end

function HttpOps:close()
    if self.server then
        self.server:close()
    end
end

return HttpOps
EOF

cat >"$app_node/src/main.lua" <<'EOF'
local config = require("etc.cfg")
local node = require("node")
local nodes = require("network.nodes")

node.init(function(instance)
    instance:launch("ops_worker", 1, nil, ".ops_worker")
    instance:launch("http_ops", 1, config.http, ".http_ops")
    nodes.open()
end)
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

cat >"$probe/src/service/local_probe/init.lua" <<'EOF'
local class = require("class")

local LocalProbe = class()
LocalProbe.commands = {
    ping_probe = true,
    slow = true,
}

function LocalProbe:ctor()
end

function LocalProbe:ping_probe(_, value)
    return "local:" .. tostring(value)
end

function LocalProbe:slow()
    return "fast_ok"
end

return LocalProbe
EOF

(cd "$app_node" && NODE_CONTROL_DIR="$temp_dir/ctrl-app" \
    ../skynet_base/3rd/skynet/skynet etc/config) >"$app_log" 2>&1 &
app_pid=$!

wait_file "$app_pid" "$temp_dir/ctrl-app/skynet-ready"

# 1. 运行 Skynet 探针节点验证 network.rpc（本地/跨节点 call/call_timeout/send/select_call）及全部辅助组件
probe_output=$(
    cd "$probe"
    HTTP_METRICS_CLUSTER_PORT="$cluster_port" \
        ../skynet_base/3rd/skynet/skynet ../skynet_base/tests/integration/http_metrics_probe.config 2>&1
) || {
    printf '%s\n' "$probe_output" >&2
    exit 1
}
printf '%s\n' "$probe_output" | grep -q HTTP_METRICS_PROBE_OK || {
    printf '%s\n' "$probe_output" >&2
    exit 1
}

# 2. 验证真实 HTTP 端点（/healthz、/items/:id、404、405、413、/log_level、/metrics）
base_url="http://127.0.0.1:${http_port}"

python3 - "$base_url" <<'PY'
import json
import sys
import urllib.error
import urllib.request

base_url = sys.argv[1]


def request(method, path, body=None, headers=None):
    data = body.encode("utf-8") if isinstance(body, str) else body
    req = urllib.request.Request(base_url + path, data=data, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, {k.lower(): v for k, v in resp.headers.items()}, resp.read().decode("utf-8")
    except urllib.error.HTTPError as err:
        return err.code, {k.lower(): v for k, v in err.headers.items()}, err.read().decode("utf-8")


# GET /healthz
status, headers, body = request("GET", "/healthz")
assert status == 200, (status, body)
assert headers.get("connection", "").lower() == "close", headers
payload = json.loads(body)
assert payload == {"ok": True, "level": "info"}, payload

# GET /items/:id + URL 解码 + query
status, headers, body = request("GET", "/items/a%20b+c?tag=one+two")
assert status == 200, (status, body)
payload = json.loads(body)
assert payload["id"] == "a b+c", payload
assert payload["tag"] == "one two", payload
assert payload["raw_url"] == "/items/a%20b+c?tag=one+two", payload

# 404 Not Found
status, headers, body = request("GET", "/does-not-exist")
assert status == 404, (status, body)

# 405 Method Not Allowed + Allow header
status, headers, body = request("DELETE", "/healthz")
assert status == 405, (status, body)
assert headers.get("allow") == "GET", headers

# 413 Payload Too Large (> max_body_bytes = 64)
status, headers, body = request("POST", "/echo", "x" * 128, {"Content-Type": "text/plain"})
assert status == 413, (status, body)

# POST /log_level -> 全节点广播切换为 debug
status, headers, body = request("POST", "/log_level", json.dumps({"level": "debug"}), {"Content-Type": "application/json"})
assert status == 200, (status, body)
payload = json.loads(body)
assert payload["level"] == "debug", payload
assert payload["updated"] == 3 and payload["failed"] == 0, payload

# 确认 /healthz 反映新日志级别
status, _, body = request("GET", "/healthz")
assert status == 200 and json.loads(body)["level"] == "debug", body

# GET /metrics（验证无自调用死锁、无重复 HELP/TYPE 头、包含内建与自定义指标）
status, headers, body = request("GET", "/metrics")
assert status == 200, (status, body)
assert headers.get("connection", "").lower() == "close", headers
assert headers.get("content-type", "").startswith("text/plain"), headers
assert body.endswith("\n"), "Prometheus 文本必须以换行结尾"

help_seen = {}
type_seen = {}
samples = {}
for line in body.splitlines():
    if line.startswith("# HELP "):
        name = line.split(" ", 3)[2]
        assert name not in help_seen, f"重复的 # HELP 头: {name}"
        help_seen[name] = line
    elif line.startswith("# TYPE "):
        parts = line.split(" ")
        name, kind = parts[2], parts[3]
        assert name not in type_seen, f"重复的 # TYPE 头: {name}"
        assert kind in ("counter", "gauge", "histogram"), line
        type_seen[name] = kind
    elif line:
        metric_key, raw_val = line.rsplit(" ", 1)
        samples[metric_key] = float(raw_val)

assert samples.get('skynet_service_up{service=".ops_worker"}') == 1.0, samples
assert 'skynet_service_up{service=".http_ops"}' not in samples, "Node:metrics 应跳过调用方避免自调用死锁"
assert samples.get('skynet_service_memory_bytes{service=".main"}', 0) > 0, samples
assert samples.get('skynet_service_memory_bytes{service=".ops_worker"}', 0) > 0, samples
assert samples.get('skynet_service_cpu_seconds_total{service=".ops_worker"}', -1) >= 0, samples
assert samples.get('skynet_service_messages_total{service=".ops_worker"}', 0) >= 2.0, samples
assert samples.get('skynet_node_memory_bytes', 0) > 0, samples
assert samples.get('skynet_service_commands_total{command="work",service=".ops_worker"}', 0) >= 2.0, samples
assert samples.get('demo_jobs_total{service=".ops_worker"}', 0) >= 2.0, samples
assert samples.get('demo_timer_ticks{service=".ops_worker"}', 0) >= 1.0, samples
assert samples.get('demo_work_duration_seconds_count{service=".ops_worker"}', 0) >= 2.0, samples
assert samples.get('demo_work_duration_seconds_bucket{service=".ops_worker",le="+Inf"}', 0) >= 2.0, samples
assert type_seen.get("demo_jobs_total") == "counter", type_seen
assert type_seen.get("demo_timer_ticks") == "gauge", type_seen
assert type_seen.get("demo_work_duration_seconds") == "histogram", type_seen
assert type_seen.get("skynet_service_cpu_seconds_total") == "counter", type_seen
assert type_seen.get("skynet_service_messages_total") == "counter", type_seen
assert type_seen.get("skynet_node_memory_bytes") == "gauge", type_seen
PY

# 3. 验证 deploy/healthcheck.lua（200 通过、非 200 与未监听端口失败）
"$base_dir/bin/lua" "$base_dir/deploy/healthcheck.lua" "$http_port"
if "$base_dir/bin/lua" "$base_dir/deploy/healthcheck.lua" "$http_port" /does-not-exist 2>/dev/null; then
    printf '%s\n' 'healthcheck.lua 对 404 路径应返回非 0' >&2
    exit 1
fi
if "$base_dir/bin/lua" "$base_dir/deploy/healthcheck.lua" 1 2>/dev/null; then
    printf '%s\n' 'healthcheck.lua 对未监听端口应返回非 0' >&2
    exit 1
fi

touch "$temp_dir/ctrl-app/skynet-stop"
app_status=0
wait "$app_pid" || app_status=$?
app_pid=
if [ "$app_status" -ne 0 ]; then
    printf 'HTTP/Metrics 冒烟节点关服退出码异常: %s\n' "$app_status" >&2
    exit 1
fi

printf '%s\n' '底座 HTTP 服务、指标采集、日志级别广播、Timer/EventBus/KeyedQueue 与 network.rpc 真实集成冒烟通过'
