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

    it("有界调用通过 clusterd 有界解析未缓存远端代理，支持超时返回、失败隔离与剩余预算扣减", function()
        local now_ticks = 1000
        local clusterd_handle = 8000
        local queried_services = {}
        local recorded_batches = {}

        package.loaded.skynet.now = function()
            return now_ticks
        end
        package.loaded.skynet.queryservice = function(name)
            queried_services[#queried_services + 1] = name
            return clusterd_handle
        end

        -- 1. proxy 超时：clusterd 挂起不回包，在 timeout_ticks 内返回 timeout 且不写入缓存
        select_handler = function(items, timeout)
            recorded_batches[#recorded_batches + 1] = { items = items, timeout = timeout }
            now_ticks = now_ticks + timeout
            return function()
                return nil
            end
        end
        assert.are.equal(base_error.timeout, rpc.call_timeout(rpc.remote("missing_node", "@svc"), 50, "ping"))
        assert.same({ "clusterd" }, queried_services)
        assert.are.equal(0, #proxy_calls)
        assert.are.equal(0, #base_calls)
        assert.is_nil(rpc._proxies["missing_node\0@svc"])
        assert.are.equal(1, #recorded_batches)
        assert.are.equal(50, recorded_batches[1].timeout)
        assert.same(table.pack(clusterd_handle, "lua", "proxy", "missing_node", "@svc"), recorded_batches[1].items[1])

        -- 2. proxy 失败（clusterd 返回 false）：返回 call_fail 且不缓存
        select_handler = function(items, timeout)
            recorded_batches[#recorded_batches + 1] = { items = items, timeout = timeout }
            local sent = false
            return function()
                if sent then return nil end
                sent = true
                return items[1], false
            end
        end
        assert.are.equal(base_error.call_fail, rpc.call(rpc.remote("broken_node", "@svc"), "ping"))
        assert.is_nil(rpc._proxies["broken_node\0@svc"])
        assert.are.equal(300, recorded_batches[2].timeout)

        -- 3. call_timeout 解析耗时扣减剩余预算并缓存代理句柄
        select_handler = function(items, timeout)
            recorded_batches[#recorded_batches + 1] = { items = items, timeout = timeout }
            now_ticks = now_ticks + 35
            local sent = false
            return function()
                if sent then return nil end
                sent = true
                return items[1], table.pack(9101)
            end
        end
        local code1, used_ticks1, addr1 = rpc.call_timeout(rpc.remote("node_x", "@worker"), 100, "work")
        assert.are.equal(base_error.succ, code1)
        assert.are.equal(65, used_ticks1)
        assert.are.equal(9101, addr1)
        assert.are.equal(9101, rpc._proxies["node_x\0@worker"])

        -- 4. call 解析耗时扣减默认 300 ticks 预算
        select_handler = function(items, timeout)
            recorded_batches[#recorded_batches + 1] = { items = items, timeout = timeout }
            now_ticks = now_ticks + 40
            local sent = false
            return function()
                if sent then return nil end
                sent = true
                return items[1], table.pack(9102)
            end
        end
        local code2, used_ticks2, addr2 = rpc.call(rpc.remote("node_y", "@worker"), "work")
        assert.are.equal(base_error.succ, code2)
        assert.are.equal(260, used_ticks2)
        assert.are.equal(9102, addr2)
        assert.are.equal("call_timeout", base_calls[#base_calls].kind)

        -- 5. proxy 在预算耗尽瞬间才返回：缓存代理但不以 <=0 预算继续发起 RPC
        local base_calls_before = #base_calls
        select_handler = function(items, timeout)
            recorded_batches[#recorded_batches + 1] = { items = items, timeout = timeout }
            now_ticks = now_ticks + timeout
            local sent = false
            return function()
                if sent then return nil end
                sent = true
                return items[1], table.pack(9103)
            end
        end
        assert.are.equal(base_error.timeout, rpc.call_timeout(rpc.remote("node_z", "@worker"), 20, "work"))
        assert.are.equal(9103, rpc._proxies["node_z\0@worker"])
        assert.are.equal(base_calls_before, #base_calls)
    end)

    it("select_call 并行解析全部未缓存远端代理、去重目标并扣减 RPC select 预算", function()
        local now_ticks = 2000
        local clusterd_handle = 8001
        local batches = {}

        package.loaded.skynet.now = function()
            return now_ticks
        end
        package.loaded.skynet.queryservice = function()
            return clusterd_handle
        end

        local phase = 0
        select_handler = function(items, timeout)
            phase = phase + 1
            batches[phase] = { items = items, timeout = timeout }
            if phase == 1 then
                -- 第 1 阶段：单次并行批量向 clusterd 请求代理（耗时 25 ticks）
                now_ticks = now_ticks + 25
                local idx = 0
                return function()
                    while true do
                        idx = idx + 1
                        local req = items[idx]
                        if not req then return nil end
                        assert.are.equal(clusterd_handle, req[1])
                        assert.are.equal("proxy", req[3])
                        if req[4] == "node_a" then
                            return req, table.pack(9201)
                        elseif req[4] == "node_b" then
                            return req, table.pack(9202)
                        elseif req[4] == "bad_node" then
                            return req, false
                        end
                    end
                end
            end
            -- 第 2 阶段：真正业务 RPC 扇出，应收到扣减后的剩余预算
            local idx = 0
            return function()
                idx = idx + 1
                local req = items[idx]
                if not req then return nil end
                return req, table.pack(base_error.succ, "reply:" .. tostring(req[1]))
            end
        end

        local results = rpc.select_call({
            local_ok = ".local",
            a1 = rpc.remote("node_a", "@echo"),
            a2 = rpc.remote("node_a", "@echo"),
            b1 = rpc.remote("node_b", "@echo"),
            bad = rpc.remote("bad_node", "@echo"),
        }, 120, "ping")

        assert.are.equal(0, #proxy_calls)
        assert.are.equal(2, #batches)
        -- 3 个唯一未缓存远端目标在同一批内并行解析（node_a/@echo 去重）
        assert.are.equal(120, batches[1].timeout)
        assert.are.equal(3, #batches[1].items)
        -- 第 2 阶段使用扣减 25 ticks 后的剩余预算 95 ticks
        assert.are.equal(95, batches[2].timeout)
        assert.are.equal(base_error.succ, results.local_ok.code)
        assert.are.equal("reply:.local", results.local_ok.value)
        assert.are.equal(base_error.succ, results.a1.code)
        assert.are.equal("reply:9201", results.a1.value)
        assert.are.equal(base_error.succ, results.a2.code)
        assert.are.equal("reply:9201", results.a2.value)
        assert.are.equal(base_error.succ, results.b1.code)
        assert.are.equal("reply:9202", results.b1.value)
        assert.are.equal(base_error.call_fail, results.bad.code)

        -- 代理解析耗尽预算时，未解析目标与待发目标均直接返回 timeout，不进入第 2 阶段
        batches = {}
        phase = 0
        select_handler = function(items, timeout)
            phase = phase + 1
            batches[phase] = { items = items, timeout = timeout }
            now_ticks = now_ticks + timeout
            return function()
                return nil
            end
        end
        local timed_out = rpc.select_call({
            cached = rpc.remote("node_a", "@echo"),
            hung = rpc.remote("hung_node", "@svc"),
        }, 40, "ping")
        assert.are.equal(1, #batches)
        assert.are.equal(base_error.timeout, timed_out.hung.code)
        assert.are.equal(base_error.timeout, timed_out.cached.code)
    end)

    it("select_call 流水线并发派发：单个挂起未缓存远端绝不阻塞本地、已缓存与快速远端目标", function()
        -- 确定性迷你事件循环：同时调度 fork、wait/wakeup 与带时间线的异步 request:select
        local now_ticks = 0
        local clusterd_handle = 8002
        local ready_queue = {}
        local timers = {}
        local waiting = {}
        local select_records = {}

        local function schedule_at(at_tick, fn)
            timers[#timers + 1] = { at = at_tick, fn = fn }
        end

        local function wake_co(co)
            if waiting[co] then
                waiting[co] = nil
                ready_queue[#ready_queue + 1] = co
            end
        end

        local function run_loop()
            while true do
                while #ready_queue > 0 do
                    local co = table.remove(ready_queue, 1)
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end
                local best_idx, best_item
                for i = 1, #timers do
                    local item = timers[i]
                    if not best_item or item.at < best_item.at then
                        best_idx = i
                        best_item = item
                    end
                end
                if not best_item then
                    break
                end
                table.remove(timers, best_idx)
                if best_item.at > now_ticks then
                    now_ticks = best_item.at
                end
                best_item.fn()
            end
        end

        package.loaded.skynet.now = function()
            return now_ticks
        end
        package.loaded.skynet.queryservice = function()
            return clusterd_handle
        end
        package.loaded.skynet.fork = function(fn)
            ready_queue[#ready_queue + 1] = coroutine.create(fn)
        end
        package.loaded.skynet.wait = function(co)
            waiting[co] = true
            coroutine.yield()
        end
        package.loaded.skynet.wakeup = function(co)
            wake_co(co)
        end

        -- 每个请求按目标定义延迟和返回内容；nil 表示挂起永不返回
        local response_plan = {}
        select_handler = function(items, timeout)
            select_records[#select_records + 1] = {
                started_at = now_ticks,
                timeout = timeout,
                count = #items,
                first_addr = items[1] and items[1][1] or nil,
            }
            local co = coroutine.running()
            local delivered = {}
            local remaining_count = #items
            local timed_out = false

            for i = 1, #items do
                local req = items[i]
                local plan = response_plan[req[1]]
                if type(plan) == "function" then
                    plan = plan(req)
                end
                if plan then
                    schedule_at(now_ticks + plan.delay, function()
                        if timed_out then
                            return
                        end
                        delivered[#delivered + 1] = { req = req, resp = plan.resp }
                        remaining_count = remaining_count - 1
                        wake_co(co)
                    end)
                end
            end

            schedule_at(now_ticks + timeout, function()
                if remaining_count > 0 then
                    timed_out = true
                    wake_co(co)
                end
            end)

            return function()
                while true do
                    if #delivered > 0 then
                        local item = table.remove(delivered, 1)
                        return item.req, item.resp
                    end
                    if remaining_count == 0 or timed_out then
                        return nil
                    end
                    waiting[co] = true
                    coroutine.yield()
                end
            end
        end

        -- 预缓存一个远端代理，构造混合场景：本地 + 已缓存远端 + 快速未缓存远端（重复键）+ 失败远端 + 挂起远端
        rpc._proxies["cached_node\0@svc"] = 9300
        response_plan[clusterd_handle] = function(req)
            if req[4] == "fast_node" then
                return { delay = 15, resp = table.pack(9301) }
            elseif req[4] == "bad_node" then
                return { delay = 20, resp = false }
            end
            -- hung_node 不安排回包，模拟 clusterd 永久阻塞直到超时
            return nil
        end
        response_plan[".local"] = { delay = 5, resp = table.pack(base_error.succ, "reply:.local") }
        response_plan[9300] = { delay = 10, resp = table.pack(base_error.succ, "reply:9300") }
        response_plan[9301] = { delay = 10, resp = table.pack(base_error.succ, "reply:9301") }

        local results
        local done = false
        ready_queue[#ready_queue + 1] = coroutine.create(function()
            results = rpc.select_call({
                local_ok = ".local",
                cached = rpc.remote("cached_node", "@svc"),
                fast_a = rpc.remote("fast_node", "@svc"),
                fast_b = rpc.remote("fast_node", "@svc"),
                bad = rpc.remote("bad_node", "@svc"),
                hung = rpc.remote("hung_node", "@svc"),
            }, 100, "ping")
            done = true
        end)

        run_loop()
        assert.is_true(done)
        assert.are.equal(base_error.succ, results.local_ok.code)
        assert.are.equal("reply:.local", results.local_ok.value)
        assert.are.equal(base_error.succ, results.cached.code)
        assert.are.equal("reply:9300", results.cached.value)
        assert.are.equal(base_error.succ, results.fast_a.code)
        assert.are.equal("reply:9301", results.fast_a.value)
        assert.are.equal(base_error.succ, results.fast_b.code)
        assert.are.equal("reply:9301", results.fast_b.value)
        assert.are.equal(base_error.call_fail, results.bad.code)
        assert.are.equal(base_error.timeout, results.hung.code)
        -- fast_node 在 t=15 立即获得 100-15=85 ticks 预算并发出（不等 hung_node 超时）
        local saw_fast_dispatch = false
        for _, rec in ipairs(select_records) do
            if rec.first_addr == 9301 then
                saw_fast_dispatch = true
                assert.are.equal(15, rec.started_at)
                assert.are.equal(85, rec.timeout)
                assert.are.equal(2, rec.count)
            end
        end
        assert.is_true(saw_fast_dispatch)

        -- 反向时序：所有代理解析在 t=10 结束，而业务 RPC 在 t=40 才完成，主协程正确 wait/wakeup 等待全部结果
        now_ticks = 0
        select_records = {}
        rpc.clear_cache()
        response_plan = {
            [clusterd_handle] = function(req)
                if req[4] == "slow_rpc_node" then
                    return { delay = 10, resp = table.pack(9302) }
                end
                return nil
            end,
            [".local"] = { delay = 35, resp = table.pack(base_error.succ, "local_late") },
            [9302] = { delay = 30, resp = table.pack(base_error.succ, "remote_late") },
        }
        local results2
        local done2 = false
        local finished_at2
        ready_queue[#ready_queue + 1] = coroutine.create(function()
            results2 = rpc.select_call({
                local_late = ".local",
                remote_late = rpc.remote("slow_rpc_node", "@svc"),
            }, 100, "ping")
            finished_at2 = now_ticks
            done2 = true
        end)

        run_loop()
        assert.is_true(done2)
        assert.are.equal(40, finished_at2)
        assert.are.equal(base_error.succ, results2.local_late.code)
        assert.are.equal("local_late", results2.local_late.value)
        assert.are.equal(base_error.succ, results2.remote_late.code)
        assert.are.equal("remote_late", results2.remote_late.value)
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
