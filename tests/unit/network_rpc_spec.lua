local Scope = require("testkit.modules")
local base_error = require("base_error")

describe("network.rpc", function()
    local scope
    local rpc
    local base_calls
    local proxy_calls
    local cluster_sends
    local proxy_results
    local cluster_send_error
    local select_handler

    before_each(function()
        base_calls = {}
        proxy_calls = {}
        cluster_sends = {}
        proxy_results = {
            ["node_a\0@echo"] = 9001,
            ["node_a\0@worker"] = 9002,
            ["node_b\0@echo"] = 9003,
            ["node_2\0@echo"] = 9004,
            ["node\0@echo"] = 9005,
        }
        cluster_send_error = nil
        select_handler = nil

        scope = Scope.new({
            ["network.rpc"] = false,
            ["log"] = false,
            ["rpc"] = {
                call = function(address, command, ...)
                    base_calls[#base_calls + 1] = {
                        kind = "call",
                        address = address,
                        command = command,
                        args = table.pack(...),
                    }
                    return base_error.succ, "ok:" .. tostring(address) .. ":" .. command
                end,
                call_timeout = function(ticks, address, command, ...)
                    base_calls[#base_calls + 1] = {
                        kind = "call_timeout",
                        ticks = ticks,
                        address = address,
                        command = command,
                        args = table.pack(...),
                    }
                    return base_error.succ, ticks, address
                end,
                call_no_timeout = function(address, command, ...)
                    base_calls[#base_calls + 1] = {
                        kind = "call_no_timeout",
                        address = address,
                        command = command,
                        args = table.pack(...),
                    }
                    return base_error.succ, "no_timeout:" .. tostring(address)
                end,
                send = function(address, command, ...)
                    base_calls[#base_calls + 1] = {
                        kind = "send",
                        address = address,
                        command = command,
                        args = table.pack(...),
                    }
                    return base_error.succ
                end,
            },
            ["skynet.cluster"] = {
                proxy = function(node, service)
                    proxy_calls[#proxy_calls + 1] = { node = node, service = service }
                    local value = proxy_results[node .. "\0" .. tostring(service)]
                    if type(value) == "function" then
                        return value()
                    end
                    return value
                end,
                send = function(node, service, ...)
                    if cluster_send_error then
                        error(cluster_send_error)
                    end
                    cluster_sends[#cluster_sends + 1] = {
                        node = node,
                        service = service,
                        args = table.pack(...),
                    }
                end,
            },
            skynet = {
                error = function() end,
                request = function()
                    local items = {}
                    return {
                        add = function(self, req)
                            items[#items + 1] = req
                            return self
                        end,
                        select = function(_, timeout)
                            return assert(select_handler)(items, timeout)
                        end,
                    }
                end,
            },
        })
        rpc = require("network.rpc")
    end)

    after_each(function()
        scope:restore()
    end)

    it("支持本地目标直接转发至 base/rpc 并保持 call_timeout 参数顺序", function()
        local code, reply = rpc.call(".worker", "ping", "hi", nil, false)
        assert.are.equal(base_error.succ, code)
        assert.are.equal("ok:.worker:ping", reply)
        assert.are.equal("call", base_calls[1].kind)
        assert.are.equal(".worker", base_calls[1].address)
        assert.are.equal("ping", base_calls[1].command)
        assert.same(table.pack("hi", nil, false), base_calls[1].args)

        local tcode, ticks, addr = rpc.call_timeout(42, 120, "status")
        assert.are.equal(base_error.succ, tcode)
        assert.are.equal(120, ticks)
        assert.are.equal(42, addr)
        assert.are.equal("call_timeout", base_calls[2].kind)

        local ncode, nreply = rpc.call_no_timeout(".database", "save", { id = 1 })
        assert.are.equal(base_error.succ, ncode)
        assert.are.equal("no_timeout:.database", nreply)
        assert.are.equal("call_no_timeout", base_calls[3].kind)

        assert.are.equal(base_error.succ, rpc.send(".worker", "notify", 1))
        assert.are.equal("send", base_calls[4].kind)
        assert.are.equal(0, #proxy_calls)
    end)

    it("缓存远端 cluster.proxy 句柄并按节点精确失效与原地清空", function()
        local remote_a = rpc.remote("node_a", "@echo")
        local code1, reply1 = rpc.call(remote_a, "ping", "one")
        local code2, reply2 = rpc.call_timeout(remote_a, 80, "ping", "two")
        local code3 = rpc.call_no_timeout(rpc.remote("node_a", "@worker"), "flush")
        local code4 = rpc.call(rpc.remote("node_b", "@echo"), "ping")

        assert.are.equal(base_error.succ, code1)
        assert.are.equal("ok:9001:ping", reply1)
        assert.are.equal(base_error.succ, code2)
        assert.are.equal(80, reply2)
        assert.are.equal(base_error.succ, code3)
        assert.are.equal(base_error.succ, code4)
        assert.are.equal(3, #proxy_calls)

        -- 节点前缀不误删同前缀的其他节点（node vs node_2）
        rpc.call(rpc.remote("node", "@echo"), "ping")
        rpc.call(rpc.remote("node_2", "@echo"), "ping")
        local cache_ref = rpc._proxies

        rpc.invalidate("node")
        assert.is_nil(rpc._proxies["node\0@echo"])
        assert.are.equal(9004, rpc._proxies["node_2\0@echo"])

        rpc.invalidate("node_a")
        assert.is_nil(rpc._proxies["node_a\0@echo"])
        assert.is_nil(rpc._proxies["node_a\0@worker"])
        assert.are.equal(9003, rpc._proxies["node_b\0@echo"])

        rpc.clear_cache()
        assert.are.equal(cache_ref, rpc._proxies)
        assert.is_nil(next(rpc._proxies))
    end)

    it("cluster.proxy 失败或返回空句柄时返回 call_fail 且不缓存", function()
        proxy_results["bad_node\0@echo"] = function()
            error("node absent")
        end
        proxy_results["nil_node\0@echo"] = nil

        assert.are.equal(base_error.call_fail, rpc.call(rpc.remote("bad_node", "@echo"), "ping"))
        assert.are.equal(base_error.call_fail, rpc.call_timeout(rpc.remote("nil_node", "@echo"), 50, "ping"))
        assert.are.equal(base_error.call_fail, rpc.call_no_timeout(rpc.remote("bad_node", "@echo"), "ping"))
        assert.is_nil(next(rpc._proxies))
    end)

    it("远端 send 走非让出 cluster.send 且不附加 lua 协议参数", function()
        local remote = rpc.remote("node_a", "@echo")
        local code = rpc.send(remote, "deliver", 101, nil, "payload")
        assert.are.equal(base_error.succ, code)
        assert.are.equal(1, #cluster_sends)
        assert.are.equal("node_a", cluster_sends[1].node)
        assert.are.equal("@echo", cluster_sends[1].service)
        -- 验证第一个附加参数就是 method（不是 "lua"），且完整保留 nil 参数
        assert.same(table.pack("deliver", 101, nil, "payload"), cluster_sends[1].args)
        assert.are.equal(0, #proxy_calls)

        cluster_send_error = "pack failed"
        assert.are.equal(base_error.call_fail, rpc.send(remote, "deliver", 1))
    end)

    it("select_call 支持混合本地与远端并行扇出、超时隔离、失败隔离与重复地址区分", function()
        assert.same({}, rpc.select_call({}, 100, "ping"))

        proxy_results["dead_node\0@svc"] = function()
            error("unreachable")
        end

        local seen_timeout
        select_handler = function(items, timeout)
            seen_timeout = timeout
            local index = 0
            return function()
                while true do
                    index = index + 1
                    local req = items[index]
                    if not req then
                        return nil
                    end
                    local addr = req[1]
                    if addr == ".fast" then
                        return req, table.pack(base_error.succ, "local_ok", nil, false)
                    elseif addr == 9001 then
                        return req, table.pack(base_error.succ, "remote_ok")
                    elseif addr == ".fail" then
                        return req, false
                    end
                    -- 跳过 .slow，模拟该目标超时未返回
                end
            end
        end

        local results = rpc.select_call({
            fast_a = ".fast",
            fast_b = ".fast",
            remote = rpc.remote("node_a", "@echo"),
            failed = ".fail",
            slow = ".slow",
            dead = rpc.remote("dead_node", "@svc"),
        }, 150, "metrics", "arg1")

        assert.are.equal(150, seen_timeout)
        assert.are.equal(base_error.succ, results.fast_a.code)
        assert.are.equal("local_ok", results.fast_a.value)
        assert.same(table.pack("local_ok", nil, false), results.fast_a.values)
        assert.are.equal(base_error.succ, results.fast_b.code)
        assert.are.equal(base_error.succ, results.remote.code)
        assert.are.equal("remote_ok", results.remote.value)
        assert.are.equal(base_error.call_fail, results.failed.code)
        assert.are.equal(base_error.timeout, results.slow.code)
        assert.are.equal(base_error.call_fail, results.dead.code)

        -- 支持数组形式且默认超时为 300 ticks
        select_handler = function(items, timeout)
            seen_timeout = timeout
            local i = 0
            return function()
                i = i + 1
                local req = items[i]
                if not req then return nil end
                return req, table.pack(base_error.succ, i)
            end
        end
        local arr_results = rpc.select_call({ ".w1", ".w2" }, nil, "ping")
        assert.are.equal(300, seen_timeout)
        assert.are.equal(base_error.succ, arr_results[1].code)
        assert.are.equal(base_error.succ, arr_results[2].code)
    end)

    it("热更新后保留已缓存的 _proxies 表引用且通过 hotfix.reload 校验", function()
        local hotfix = require("hotfix")
        rpc.call(rpc.remote("node_a", "@echo"), "ping")
        local original_cache = rpc._proxies
        assert.are.equal(9001, original_cache["node_a\0@echo"])

        local ok, err = hotfix.reload({ "network.rpc" }, { skip_cache_clear = true })
        assert.is_nil(err)
        assert.is_true(ok)
        assert.are.equal(original_cache, rpc._proxies)
        assert.are.equal(9001, rpc._proxies["node_a\0@echo"])
    end)

    it("拒绝无效目标、方法名和超时值", function()
        assert.has_error(function() rpc.remote("", "@echo") end)
        assert.has_error(function() rpc.remote("node_a", "") end)
        assert.has_error(function() rpc.call(nil, "ping") end)
        assert.has_error(function() rpc.call(".svc", "") end)
        assert.has_error(function() rpc.call_timeout(".svc", 0, "ping") end)
        assert.has_error(function() rpc.call_timeout(".svc", 1.5, "ping") end)
        assert.has_error(function() rpc.invalidate("") end)
    end)
end)
