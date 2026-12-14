local skynet = require("skynet")
local driver = require("skynet.socketdriver")
local socket = require("skynet.socket")
local config = require("etc.cfg")

-- 统一大小包发送优先级，避免 >32 KiB 跨节点大请求被小包插队乱序或饿死。
socket.lwrite = socket.write
-- K8s Pod 被强杀后旧连接可能滞留未确认发送缓冲，关闭前先 shutdown 强制断 fd，避免 socket.close 死等排空。
local orig_close = socket.close
socket.close = function(id)
    socket.shutdown(id)
    return orig_close(id)
end
-- K8s Service 短暂 0-endpoint 时 conntrack 可能缓存未 DNAT 条目，Linux 默认 SYN 重试 127s；限制集群建连超时，及时换源端口重试。
local CONNECT_TIMEOUT_TICKS = 300
local pending_connect = {}
local connect_guard_mt = {
    __close = function(guard)
        guard.token.done = true
        if pending_connect[guard.co] == guard.token then
            pending_connect[guard.co] = nil
        end
    end,
}
local orig_driver_connect = driver.connect
local orig_open = socket.open
driver.connect = function(addr, port)
    local id = orig_driver_connect(addr, port)
    local token = pending_connect[coroutine.running()]
    if token and type(id) == "number" and id >= 0 then
        skynet.timeout(CONNECT_TIMEOUT_TICKS, function()
            if not token.done then
                token.done = true
                token.timed_out = true
                driver.shutdown(id)
            end
        end)
    end
    return id
end
socket.open = function(addr, port)
    local co = coroutine.running()
    local token = { done = false, timed_out = false }
    local guard <close> = setmetatable({ co = co, token = token }, connect_guard_mt)
    local _ = guard
    pending_connect[co] = token
    local id, err = orig_open(addr, port)
    token.done = true
    if token.timed_out then
        if id then
            pcall(socket.close, id)
        end
        return nil, "connect timeout"
    end
    return id, err
end
assert(loadfile(config.runtime.skynet_root .. "service/clustersender.lua"))(...)
