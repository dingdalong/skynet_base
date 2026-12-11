local class = require("class")
local Scope = require("testkit.modules")
local Timer = require("helper.timer")

---确定性虚拟时钟 + Skynet 协程调度仿真器（模拟 fork、sleep(ticks, token)、wakeup(token)）。
local function make_scheduler()
    local now_ticks = 0
    local fork_queue = {}
    local sleepers = {}
    local sleep_calls = {}
    local wakeup_calls = 0
    local fork_count = 0

    local function run_forks()
        while #fork_queue > 0 do
            local co = table.remove(fork_queue, 1)
            local ok, err = coroutine.resume(co)
            assert(ok, err)
        end
    end

    local function now_fn()
        return now_ticks
    end

    local function fork_fn(fn)
        fork_count = fork_count + 1
        local co = coroutine.create(fn)
        fork_queue[#fork_queue + 1] = co
        return co
    end

    local function sleep_fn(ticks, token)
        assert(math.type(ticks) == "integer", "sleep_fn 必须接收整数 tick")
        assert(ticks >= 0 and ticks <= 214748364, "sleep_fn ticks 超出安全 int32 范围")
        sleep_calls[#sleep_calls + 1] = ticks
        local co = coroutine.running()
        sleepers[token] = { co = co, wake_at = now_ticks + ticks }
        local reason = coroutine.yield()
        sleepers[token] = nil
        return reason
    end

    local function wakeup_fn(token)
        wakeup_calls = wakeup_calls + 1
        local item = sleepers[token]
        if item then
            sleepers[token] = nil
            fork_queue[#fork_queue + 1] = item.co
            return true
        end
        return false
    end

    local function advance(delta_ticks)
        local target = now_ticks + delta_ticks
        while true do
            run_forks()
            local earliest_token, earliest_item
            for token, item in pairs(sleepers) do
                if item.wake_at <= target then
                    if not earliest_item or item.wake_at < earliest_item.wake_at then
                        earliest_token = token
                        earliest_item = item
                    end
                end
            end
            if not earliest_item then
                break
            end
            if earliest_item.wake_at > now_ticks then
                now_ticks = earliest_item.wake_at
            end
            sleepers[earliest_token] = nil
            local ok, err = coroutine.resume(earliest_item.co)
            assert(ok, err)
        end
        now_ticks = target
        run_forks()
    end

    return {
        opts = function(extra)
            local o = {
                now_fn = now_fn,
                sleep_fn = sleep_fn,
                wakeup_fn = wakeup_fn,
                fork_fn = fork_fn,
            }
            if extra then
                for k, v in pairs(extra) do
                    o[k] = v
                end
            end
            return o
        end,
        advance = advance,
        run_forks = run_forks,
        now = function() return now_ticks end,
        set_now = function(v) now_ticks = v end,
        sleep_calls = function() return sleep_calls end,
        wakeup_calls = function() return wakeup_calls end,
        fork_count = function() return fork_count end,
        sleeper_count = function()
            local n = 0
            for _ in pairs(sleepers) do
                n = n + 1
            end
            return n
        end,
    }
end

describe("helper.timer", function()
    local scope, logs

    before_each(function()
        logs = {}
        scope = Scope.new({
            log = false,
            skynet = {
                error = function(message)
                    logs[#logs + 1] = message
                end,
            },
        })
    end)

    after_each(function()
        scope:restore()
    end)

    it("按最小堆顺序触发 after 定时器，同截止时间保持 FIFO 且透传含 nil 参数", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local fired = {}

        local sink = {
            record = function(_, tag, a, b)
                fired[#fired + 1] = { at = sched.now(), tag = tag, a = a, b = b }
            end,
        }

        timer:after(0.5, sink, "record", "t50", 1, 2)
        timer:after(0.14, sink, "record", "t14_a", nil, "x")
        timer:after(0.14, sink, "record", "t14_b", "y", nil)
        timer:after(0.29, sink, "record", "t29")
        timer:after(0, sink, "record", "t0")

        assert.are.equal(5, timer:size())
        sched.advance(0)
        assert.are.equal(4, timer:size())
        assert.same({ { at = 0, tag = "t0" } }, fired)

        sched.advance(14)
        assert.are.equal(2, timer:size())
        assert.are.equal("t14_a", fired[2].tag)
        assert.are.equal(14, fired[2].at)
        assert.is_nil(fired[2].a)
        assert.are.equal("x", fired[2].b)
        assert.are.equal("t14_b", fired[3].tag)
        assert.are.equal(14, fired[3].at)

        sched.advance(15)
        assert.are.equal(1, timer:size())
        assert.are.equal("t29", fired[4].tag)
        assert.are.equal(29, fired[4].at)

        sched.advance(21)
        assert.are.equal(0, timer:size())
        assert.are.equal("t50", fired[5].tag)
        assert.are.equal(50, fired[5].at)
        assert.are.equal(0, sched.sleeper_count())
        assert.is_false(timer.pump_running)
    end)

    it("插入更早截止时间时唤醒单个泵循环且不创建多余泵协程", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local fired = {}
        local sink = {
            on_fire = function(_, label)
                fired[#fired + 1] = { label = label, at = sched.now() }
            end,
        }

        timer:after(10, sink, "on_fire", "late")
        sched.run_forks()
        assert.are.equal(1, sched.fork_count())
        assert.are.equal(1, sched.sleeper_count())

        -- 连续插入多个更早定时器，仍复用同一泵协程
        timer:after(5, sink, "on_fire", "mid")
        timer:after(1, sink, "on_fire", "early")
        sched.advance(100)
        assert.same({ { label = "early", at = 100 } }, fired)

        sched.advance(400)
        assert.same({
            { label = "early", at = 100 },
            { label = "mid",   at = 500 },
        }, fired)

        sched.advance(500)
        assert.same({
            { label = "early", at = 100 },
            { label = "mid",   at = 500 },
            { label = "late",  at = 1000 },
        }, fired)
        -- 1 个泵协程 + 3 个回调协程 = 4 次 fork
        assert.are.equal(4, sched.fork_count())
    end)

    it("支持超长延时分片睡眠，确保所有 sleep tick 为安全 int32 整数", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts({ max_sleep_ticks = 1000 }))
        local fired_at
        local sink = {
            done = function() fired_at = sched.now() end,
        }

        -- 25 秒 = 2500 ticks，按 1000 分片应为 1000, 1000, 500
        timer:after(25, sink, "done")
        sched.advance(2500)
        assert.are.equal(2500, fired_at)
        assert.same({ 1000, 1000, 500 }, sched.sleep_calls())

        -- 默认单次睡眠分片上限为 6000 ticks（60 秒）
        local default_sched = make_scheduler()
        local default_timer = Timer:new(default_sched.opts())
        assert.are.equal(6000, default_timer.max_sleep_ticks)
        local long_fired_at
        default_timer:after(150, { done = function() long_fired_at = default_sched.now() end }, "done")
        default_sched.advance(15000)
        assert.are.equal(15000, long_fired_at)
        assert.same({ 6000, 6000, 3000 }, default_sched.sleep_calls())
    end)

    it("cancel 堆顶或唯一活跃定时器时绝不唤醒睡眠中的泵协程，避免遗留 BREAK 会话", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local fired = {}
        local sink = {
            on_fire = function(_, tag)
                fired[#fired + 1] = { tag = tag, at = sched.now() }
            end,
        }

        local root_id = timer:after(1, sink, "on_fire", "root")
        timer:after(5, sink, "on_fire", "later")
        sched.run_forks()
        assert.are.equal(1, sched.sleeper_count())
        assert.are.equal(0, sched.wakeup_calls())

        -- 取消堆顶定时器不应调用 wakeup
        assert.is_true(timer:cancel(root_id))
        assert.are.equal(0, sched.wakeup_calls())
        assert.are.equal(1, sched.sleeper_count())

        -- 推进到原堆顶到期点（100 ticks）：自然醒来跳过已取消项并继续睡剩余 400 ticks
        sched.advance(100)
        assert.same({}, fired)
        assert.are.equal(0, sched.wakeup_calls())
        sched.advance(400)
        assert.same({ { tag = "later", at = 500 } }, fired)
        assert.are.equal(0, sched.wakeup_calls())

        -- 取消唯一活跃定时器同样不唤醒泵协程，自然到期后泵退出
        local only_id = timer:after(2, sink, "on_fire", "only")
        sched.run_forks()
        assert.are.equal(1, sched.sleeper_count())
        assert.is_true(timer:cancel(only_id))
        assert.are.equal(0, sched.wakeup_calls())
        assert.are.equal(1, sched.sleeper_count())
        sched.advance(200)
        assert.are.equal(0, sched.sleeper_count())
        assert.is_false(timer.pump_running)
        assert.are.equal(1, #fired)
    end)

    it("_pump 异常恢复时退避 10 ticks 避免热自旋，并在故障解除后继续触发定时器", function()
        local sched = make_scheduler()
        local base_opts = sched.opts()
        local fail_once = true
        local now_calls = 0
        local timer = Timer:new({
            now_fn = function()
                now_calls = now_calls + 1
                -- 第 1 次在 after() 内调用，第 2 次在 _pump() 首轮进入时抛出异常
                if now_calls == 2 and fail_once then
                    fail_once = false
                    error("transient clock error")
                end
                return base_opts.now_fn()
            end,
            sleep_fn = base_opts.sleep_fn,
            wakeup_fn = base_opts.wakeup_fn,
            fork_fn = base_opts.fork_fn,
            log_tag = "timer_backoff",
        })

        local fired_at
        timer:after(0.5, { done = function() fired_at = sched.now() end }, "done")
        sched.run_forks()

        -- 异常后进入 10 ticks 退避睡眠而非立即同步重入自旋
        assert.are.equal(1, #logs)
        assert.matches("^%[timer_backoff%] pump 失败 error=.*transient clock error", logs[1])
        assert.same({ 10 }, sched.sleep_calls())
        assert.is_true(timer.pump_running)

        -- 退避 10 ticks 结束后泵重新启动，睡剩余 40 ticks 并准时在 50 ticks 触发
        sched.advance(50)
        assert.are.equal(50, fired_at)
        assert.same({ 10, 40 }, sched.sleep_calls())
        assert.is_false(timer.pump_running)
    end)

    it("every 周期定时器稳定推进并在时钟大幅跳跃时不产生触发风暴", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local times = {}
        local sink = {
            tick = function()
                times[#times + 1] = sched.now()
            end,
        }

        local id = timer:every(0.1, sink, "tick")
        sched.advance(35)
        assert.same({ 10, 20, 30 }, times)
        assert.are.equal(1, timer:size())

        -- 模拟时钟大幅跳跃：当前 35，直接跳到 200 后恢复，仅补触发一次并从 200+10 继续
        sched.set_now(200)
        sched.advance(0)
        assert.same({ 10, 20, 30, 200 }, times)

        sched.advance(10)
        assert.same({ 10, 20, 30, 200, 210 }, times)

        assert.is_true(timer:cancel(id))
        assert.is_false(timer:cancel(id))
        assert.are.equal(0, timer:size())
        sched.advance(100)
        assert.are.equal(5, #times)
    end)

    it("支持回调内安全重入 cancel、after、every、close，并可取消同 tick 尚未执行的兄弟回调", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local log_events = {}
        local sibling_id, periodic_id

        local actor = {
            first = function(self)
                log_events[#log_events + 1] = "first@" .. sched.now()
                -- 取消同 tick 已出堆等待执行的兄弟一次性定时器
                assert.is_true(timer:cancel(sibling_id))
                -- 回调内动态注册新定时器
                timer:after(0.2, self, "spawned")
            end,
            sibling = function()
                log_events[#log_events + 1] = "sibling_should_not_run"
            end,
            spawned = function(self)
                log_events[#log_events + 1] = "spawned@" .. sched.now()
                periodic_id = timer:every(0.1, self, "self_cancel")
            end,
            self_cancel = function()
                log_events[#log_events + 1] = "periodic@" .. sched.now()
                timer:cancel(periodic_id)
            end,
        }

        timer:after(0.1, actor, "first")
        sibling_id = timer:after(0.1, actor, "sibling")

        sched.advance(100)
        assert.same({ "first@10", "spawned@30", "periodic@40" }, log_events)
        assert.are.equal(0, timer:size())
        assert.is_nil(next(timer.entries))

        -- 回调内调用 close 立即阻止同 tick 后续回调并退出泵循环
        local after_close_ran = false
        local closer = {
            do_close = function() timer:close() end,
            later = function() after_close_ran = true end,
        }
        timer:after(0.1, closer, "do_close")
        timer:after(0.1, closer, "later")
        sched.advance(20)
        assert.is_false(after_close_ran)
        assert.are.equal(0, timer:size())
        assert.are.equal(0, sched.sleeper_count())
        assert.is_false(timer.pump_running)
        assert.has_error(function() timer:after(1, closer, "later") end)
    end)

    it("支持热修动态查找目标方法，并隔离回调异常与缺失方法", function()
        local Worker = class()
        function Worker:ctor()
            self.calls = {}
        end

        function Worker:on_tick(tag)
            self.calls[#self.calls + 1] = "v1:" .. tag
        end

        function Worker:boom()
            error("timer callback boom")
        end

        local sched = make_scheduler()
        local timer = Timer:new(sched.opts({ log_tag = "timer_test" }))
        local w = Worker:new()

        timer:after(0.1, w, "on_tick", "a")
        timer:after(0.1, w, "boom")
        timer:after(0.2, w, "on_tick", "b")

        sched.advance(10)
        assert.same({ "v1:a" }, w.calls)
        assert.are.equal(1, #logs)
        assert.matches("^%[timer_test%] boom 失败 error=.*timer callback boom", logs[1])

        -- 模拟热修：原地替换类表方法
        function Worker:on_tick(tag)
            self.calls[#self.calls + 1] = "v2:" .. tag
        end

        sched.advance(10)
        assert.same({ "v1:a", "v2:b" }, w.calls)

        -- 触发前目标方法被删除时记录失败日志而不崩泵循环
        local fragile = { run = function() end }
        timer:after(0.1, fragile, "run")
        fragile.run = nil
        sched.advance(10)
        assert.are.equal(2, #logs)
        assert.matches("^%[timer_test%] run 失败 error=.*定时器回调方法不存在", logs[2])
    end)

    it("close 幂等唤醒睡眠中的泵协程且默认对接 skynet 运行时函数", function()
        local sched = make_scheduler()
        local base_skynet = package.loaded.skynet
        base_skynet.now = sched.opts().now_fn
        base_skynet.sleep = sched.opts().sleep_fn
        base_skynet.wakeup = sched.opts().wakeup_fn
        base_skynet.fork = sched.opts().fork_fn

        local timer = Timer:new()
        local ran = false
        local target = { cb = function() ran = true end }
        timer:after(5, target, "cb")
        sched.run_forks()
        assert.are.equal(1, sched.sleeper_count())

        timer:close()
        timer:close()
        sched.run_forks()
        assert.are.equal(0, sched.sleeper_count())
        assert.is_false(timer.pump_running)
        assert.is_false(ran)
    end)

    it("校验非法参数边界", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts())
        local ok_target = { cb = function() end }

        assert.has_error(function() Timer:new("bad") end)
        assert.has_error(function() Timer:new({ max_sleep_ticks = 0 }) end)
        assert.has_error(function() Timer:new({ max_sleep_ticks = 214748365 }) end)
        assert.has_error(function() Timer:new({ max_sleep_ticks = 1.5 }) end)

        assert.has_error(function() timer:after(-0.1, ok_target, "cb") end)
        assert.has_error(function() timer:after(0 / 0, ok_target, "cb") end)
        assert.has_error(function() timer:after(math.huge, ok_target, "cb") end)
        assert.has_error(function() timer:every(0, ok_target, "cb") end)
        assert.has_error(function() timer:every(-1, ok_target, "cb") end)
        assert.has_error(function() timer:after(1, "not_table", "cb") end)
        assert.has_error(function() timer:after(1, ok_target, "") end)
        assert.has_error(function() timer:after(1, ok_target, "missing") end)
        assert.is_false(timer:cancel(nil))
        assert.is_false(timer:cancel(999))
    end)

    it("every 周期回调挂起超过间隔时自动跳过重入，绝不叠罗汉堆积协程", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts({ log_tag = "timer_reentry" }))
        local started = 0
        local finished = 0
        local resume_token

        local slow = {
            work = function()
                started = started + 1
                resume_token = {}
                -- 模拟回调内挂起等待外部 RPC（持续 35 ticks > interval 10 ticks）
                sched.opts().sleep_fn(35, resume_token)
                finished = finished + 1
            end,
        }

        local id = timer:every(0.1, slow, "work")
        -- t=10 首次触发并挂起
        sched.advance(10)
        assert.are.equal(1, started)
        assert.are.equal(0, finished)
        assert.are.equal(1, timer:in_flight())

        -- t=20、t=30 周期到期，但前一次仍在挂起，应全部跳过不叠加新协程
        sched.advance(25)
        assert.are.equal(1, started)
        assert.are.equal(0, finished)
        assert.are.equal(1, timer:in_flight())

        -- t=45 前一次挂起完成，in_flight 归零
        sched.advance(10)
        assert.are.equal(1, started)
        assert.are.equal(1, finished)
        assert.are.equal(0, timer:in_flight())

        -- t=50 下一个周期恢复正常触发
        sched.advance(5)
        assert.are.equal(2, started)
        assert.are.equal(1, timer:in_flight())

        timer:cancel(id)
        sched.advance(40)
        assert.are.equal(2, finished)
        assert.are.equal(0, timer:in_flight())
    end)

    it("close(wait_timeout_sec) 支持等待在途回调排空并在超时后记告警", function()
        local sched = make_scheduler()
        local timer = Timer:new(sched.opts({ log_tag = "timer_drain" }))
        local done_flag = false
        local holder = {
            slow = function()
                sched.opts().sleep_fn(20, {})
                done_flag = true
            end,
        }

        timer:after(0.1, holder, "slow")
        sched.advance(10)
        assert.are.equal(1, timer:in_flight())

        local remaining
        sched.opts().fork_fn(function()
            remaining = timer:close(0.5)
        end)
        sched.advance(25)
        assert.is_true(done_flag)
        assert.are.equal(0, remaining)
        assert.are.equal(0, #logs)

        -- 超时未排空时返回残留数量并输出 WARN 日志
        local timer2 = Timer:new(sched.opts({ log_tag = "timer_drain_timeout" }))
        timer2:after(0.1, {
            hang = function()
                sched.opts().sleep_fn(100, {})
            end,
        }, "hang")
        sched.advance(10)
        assert.are.equal(1, timer2:in_flight())

        local remaining2
        sched.opts().fork_fn(function()
            remaining2 = timer2:close(0.2)
        end)
        sched.advance(25)
        assert.are.equal(1, remaining2)
        assert.are.equal(1, #logs)
        assert.matches("定时器关闭超时", logs[1])
    end)
end)
