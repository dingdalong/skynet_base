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
local orig_driver_connect = driver.connect
local orig_open = socket.open
driver.connect = function(addr, port)
    local id = orig_driver_connect(addr, port)
    local co = coroutine.running()
    local token = { done = false, timed_out = false }
    pending_connect[co] = token
    skynet.timeout(CONNECT_TIMEOUT_TICKS, function()
        if not token.done then
            token.done = true
            token.timed_out = true
            driver.shutdown(id)
        end
    end)
    return id
end
socket.open = function(addr, port)
    local co = coroutine.running()
    local ok, id, err = pcall(orig_open, addr, port)
    local token = pending_connect[co]
    if token then
        token.done = true
        pending_connect[co] = nil
        if ok and not id and token.timed_out then
            return nil, "connect timeout"
        end
    end
    if not ok then
        error(id, 0)
    end
    return id, err
end
assert(loadfile(config.runtime.skynet_root .. "service/clustersender.lua"))(...)
