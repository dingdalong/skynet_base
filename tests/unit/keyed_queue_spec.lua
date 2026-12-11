local Scope = require("testkit.modules")
local KeyedQueue = require("helper.keyed_queue")

---构造与 `3rd/skynet/lualib/skynet/queue.lua` 语义一致的协程测试队列工厂。
local function make_test_runtime()
    local ready_queue = {}

    local function wakeup(co)
        ready_queue[#ready_queue + 1] = co
    end

    local function queue_factory()
        local current_thread = nil
        local ref = 0
        local thread_queue = {}

        local function xpcall_ret(ok, ...)
            ref = ref - 1
            if ref == 0 then
                current_thread = table.remove(thread_queue, 1)
                if current_thread then
                    wakeup(current_thread)
                end
            end
            assert(ok, (...))
            return ...
        end

        return function(fn, ...)
            local thread = coroutine.running()
            if current_thread and current_thread ~= thread then
                thread_queue[#thread_queue + 1] = thread
                coroutine.yield("queue_wait")
                assert(ref == 0)
            end
            current_thread = thread
            ref = ref + 1
            return xpcall_ret(xpcall(fn, debug.traceback, ...))
        end
    end

    local function drain_ready()
        while #ready_queue > 0 do
            local co = table.remove(ready_queue, 1)
            local ok, err = coroutine.resume(co)
            assert(ok, err)
        end
    end

    return {
        queue_factory = queue_factory,
        drain_ready = drain_ready,
    }
end

describe("helper.keyed_queue", function()
    it("同键并发协程严格串行执行，不同键互不阻塞，结束后自动清理键", function()
        local rt = make_test_runtime()
        local q = KeyedQueue:new({ queue_factory = rt.queue_factory })
        local events = {}

        local c1 = coroutine.create(function()
            return q:run("k1", function(tag)
                events[#events + 1] = tag .. ":start"
                coroutine.yield("work_c1")
                events[#events + 1] = tag .. ":end"
                return "r1", nil, "tail1"
            end, "c1")
        end)
        local c2 = coroutine.create(function()
            return q:run("k1", function(tag)
                events[#events + 1] = tag .. ":start"
                events[#events + 1] = tag .. ":end"
                return "r2"
            end, "c2")
        end)
        local c3 = coroutine.create(function()
            return q:run("k2", function()
                events[#events + 1] = "c3:run"
                return "r3"
            end)
        end)

        assert.same({ true, "work_c1" }, { coroutine.resume(c1) })
        assert.are.equal(1, q:pending("k1"))
        assert.are.equal(1, q:active_keys())

        -- c2 在同键 k1 上挂起等待
        assert.same({ true, "queue_wait" }, { coroutine.resume(c2) })
        assert.are.equal(2, q:pending("k1"))
        assert.are.equal(1, q:active_keys())

        -- c3 在不同键 k2 上立即完成
        assert.same({ true, "r3" }, { coroutine.resume(c3) })
        assert.are.equal(0, q:pending("k2"))
        assert.are.equal(1, q:active_keys())

        -- 恢复 c1 后唤醒并执行 c2
        assert.same(table.pack(true, "r1", nil, "tail1"), table.pack(coroutine.resume(c1)))
        rt.drain_ready()

        assert.same({ "c1:start", "c3:run", "c1:end", "c2:start", "c2:end" }, events)
        assert.are.equal(0, q:pending("k1"))
        assert.are.equal(0, q:active_keys())
        assert.is_nil(next(q.entries))
    end)

    it("回调抛错时通过 <close> 守卫释放计数与持锁者并唤醒后续等待者", function()
        local rt = make_test_runtime()
        local q = KeyedQueue:new({ queue_factory = rt.queue_factory })
        local second_ran = false
        local first_ok, first_err

        local c1 = coroutine.create(function()
            first_ok, first_err = pcall(q.run, q, "k1", function()
                coroutine.yield("hold")
                error("handler failed")
            end)
        end)
        local c2 = coroutine.create(function()
            return q:run("k1", function()
                second_ran = true
                return "recovered"
            end)
        end)

        assert.same({ true, "hold" }, { coroutine.resume(c1) })
        assert.same({ true, "queue_wait" }, { coroutine.resume(c2) })
        assert.are.equal(2, q:pending("k1"))

        assert.is_true(coroutine.resume(c1))
        assert.is_false(first_ok)
        assert.matches("handler failed", tostring(first_err))
        assert.are.equal(1, q:pending("k1"))

        rt.drain_ready()
        assert.is_true(second_ran)
        assert.are.equal(0, q:pending("k1"))
        assert.are.equal(0, q:active_keys())

        -- 未捕获异常使协程终止时，coroutine.close（与 Skynet suspend 一致）同样触发 <close> 清理
        local c3 = coroutine.create(function()
            q:run("k2", function()
                coroutine.yield("hold_k2")
                error("uncaught boom")
            end)
        end)
        assert.same({ true, "hold_k2" }, { coroutine.resume(c3) })
        assert.are.equal(1, q:pending("k2"))
        local ok3, err3 = coroutine.resume(c3)
        assert.is_false(ok3)
        assert.matches("uncaught boom", tostring(err3))
        coroutine.close(c3)
        assert.are.equal(0, q:pending("k2"))
        assert.are.equal(0, q:active_keys())
    end)

    it("try_run 在达到 max_pending 时返回 false, busy，成功时返回 true 与全部返回值", function()
        local rt = make_test_runtime()
        local q = KeyedQueue:new({ max_pending = 2, queue_factory = rt.queue_factory })
        local res1, res2, res3

        local c1 = coroutine.create(function()
            res1 = table.pack(q:try_run("k1", function()
                coroutine.yield("hold_c1")
                return "ok1", nil, 3
            end))
        end)
        local c2 = coroutine.create(function()
            res2 = table.pack(q:try_run("k1", function()
                return "ok2"
            end))
        end)
        local c3 = coroutine.create(function()
            res3 = table.pack(q:try_run("k1", function()
                return "should_not_run"
            end))
        end)

        assert.same({ true, "hold_c1" }, { coroutine.resume(c1) })
        assert.same({ true, "queue_wait" }, { coroutine.resume(c2) })
        assert.are.equal(2, q:pending("k1"))

        -- 第 3 个并发协程超过 max_pending=2，立即被拒绝且不增加 refs
        assert.is_true(coroutine.resume(c3))
        assert.same(table.pack(false, "busy"), res3)
        assert.are.equal(2, q:pending("k1"))

        assert.is_true(coroutine.resume(c1))
        rt.drain_ready()
        assert.same(table.pack(true, "ok1", nil, 3), res1)
        assert.same(table.pack(true, "ok2"), res2)
        assert.are.equal(0, q:pending("k1"))
        assert.are.equal(0, q:active_keys())
    end)

    it("同协程重入豁免 max_pending，且内层抛错被捕获后外层仍保留持锁者身份", function()
        local rt = make_test_runtime()
        local q = KeyedQueue:new({ max_pending = 1, queue_factory = rt.queue_factory })
        local outer_res, other_res

        local c1 = coroutine.create(function()
            outer_res = table.pack(q:try_run("k1", function()
                -- max_pending=1 时，当前持锁协程仍可重入 try_run
                local ok_in, val_in = q:try_run("k1", function()
                    return "nested"
                end)
                assert.is_true(ok_in)
                assert.are.equal("nested", val_in)

                -- 内层重入抛错并被外层 pcall 捕获后，外层仍为 owner
                local inner_ok = pcall(function()
                    q:try_run("k1", function()
                        error("inner boom")
                    end)
                end)
                assert.is_false(inner_ok)

                -- 外层再次重入依然豁免 max_pending
                local ok_again, val_again = q:try_run("k1", function()
                    coroutine.yield("mid_nested")
                    return "nested2"
                end)
                assert.is_true(ok_again)
                return val_again
            end))
        end)

        local c2 = coroutine.create(function()
            other_res = table.pack(q:try_run("k1", function()
                return "blocked"
            end))
        end)

        assert.same({ true, "mid_nested" }, { coroutine.resume(c1) })
        -- 其他协程依然受 max_pending=1 限制
        assert.is_true(coroutine.resume(c2))
        assert.same(table.pack(false, "busy"), other_res)

        assert.is_true(coroutine.resume(c1))
        assert.same(table.pack(true, "nested2"), outer_res)
        assert.are.equal(0, q:pending("k1"))
        assert.are.equal(0, q:active_keys())
    end)

    it("共享元表通过实例动态分发 _release，支持热修生效与默认 skynet.queue", function()
        local rt = make_test_runtime()
        local created = 0
        local scope = Scope.new({
            ["skynet.queue"] = function()
                created = created + 1
                return rt.queue_factory()
            end,
        })
        finally(function() scope:restore() end)

        local q = KeyedQueue:new()
        local release_calls = 0
        local orig_release = KeyedQueue._release
        finally(function() KeyedQueue._release = orig_release end)

        local co = coroutine.create(function()
            return q:run("hot", function()
                coroutine.yield("paused")
                return 42
            end)
        end)
        assert.same({ true, "paused" }, { coroutine.resume(co) })
        assert.are.equal(1, created)

        -- 挂起期间热修替换类表上的 _release，退出时守卫应调用新方法
        function KeyedQueue:_release(key, entry)
            release_calls = release_calls + 1
            return orig_release(self, key, entry)
        end

        assert.same({ true, 42 }, { coroutine.resume(co) })
        assert.are.equal(1, release_calls)
        assert.are.equal(0, q:active_keys())
    end)

    it("校验非法构造参数与调用参数", function()
        assert.has_error(function() KeyedQueue:new("bad") end)
        assert.has_error(function() KeyedQueue:new({ max_pending = 0 }) end)
        assert.has_error(function() KeyedQueue:new({ max_pending = 1.5 }) end)
        assert.has_error(function() KeyedQueue:new({ queue_factory = 123 }) end)
        assert.has_error(function() KeyedQueue:new({ running_fn = 123 }) end)

        local q = KeyedQueue:new()
        assert.has_error(function() q:run(nil, function() end) end)
        assert.has_error(function() q:run(0 / 0, function() end) end)
        assert.has_error(function() q:run("k", "not_fn") end)
        assert.has_error(function() q:try_run(nil, function() end) end)
        assert.has_error(function() q:try_run("k", nil) end)
        assert.are.equal(0, q:pending(nil))
        assert.are.equal(0, q:pending(0 / 0))
    end)
end)
