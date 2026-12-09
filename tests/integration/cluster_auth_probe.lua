local skynet = require("skynet")
local cluster = require("skynet.cluster")
local base_error = require("base_error")
local nodes = require("network.nodes")
local rpc = require("rpc")
local support = require("testkit.support")

skynet.start(function()
    local ok, failure = xpcall(function()
        local port_none = assert(tonumber(os.getenv("CLUSTER_AUTH_NONE_PORT")))
        local port_allow = assert(tonumber(os.getenv("CLUSTER_AUTH_ALLOW_PORT")))

        cluster.reload({
            node_none = "127.0.0.1:" .. tostring(port_none),
            node_allow = "127.0.0.1:" .. tostring(port_allow),
        })

        local proxy_none = cluster.proxy("node_none", "@echo")
        local code, reply = rpc.call(proxy_none, "ping", "hello")
        support.equal(code, base_error.succ, "auth=none 允许调用 ping")
        support.equal(reply, "pong:hello")

        local secret_code, secret_reply = rpc.call(proxy_none, "secret", "direct")
        support.equal(secret_code, base_error.succ, "auth=none 直通不经白名单拦截")
        support.equal(secret_reply, "secret:direct")

        -- 覆盖 >32 KiB 跨节点大包与普通小包收发（验证 clustersender/clusteragent 包装器链路）
        local payload = string.rep("X", 65536)
        local big_code, big_reply = rpc.call(proxy_none, "echo_large", payload)
        support.equal(big_code, base_error.succ, "auth=none 跨节点大包调用应成功")
        support.equal(big_reply, payload, "跨节点大包内容应完整一致")

        -- 验证 reconnect 触发 clustersender shutdown+close 后可恢复正常通信
        support.equal(nodes.reconnect("node_none", "127.0.0.1:" .. tostring(port_none)), true, "cluster reconnect 应成功")
        local after_code, after_reply = rpc.call(proxy_none, "ping", "after-reconnect")
        support.equal(after_code, base_error.succ, "reconnect 后跨节点调用应恢复")
        support.equal(after_reply, "pong:after-reconnect")

        local proxy_allow = cluster.proxy("node_allow", "@echo")
        local allow_code, allow_reply = rpc.call(proxy_allow, "ping", "allowed")
        support.equal(allow_code, base_error.succ, "auth=allowlist 应放行白名单命令")
        support.equal(allow_reply, "pong:allowed")

        local deny_code = rpc.call(proxy_allow, "secret", "blocked")
        support.equal(deny_code, base_error.call_fail, "auth=allowlist 应拒绝未登记命令")

        io.stderr:write("CLUSTER_AUTH_SMOKE_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
