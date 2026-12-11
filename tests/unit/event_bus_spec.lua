local class = require("class")
local Scope = require("testkit.modules")
local EventBus = require("helper.event_bus")

describe("helper.event_bus", function()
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

    it("按注册顺序派发事件并透传多参数含 nil", function()
        local bus = EventBus:new()
        local calls = {}
        local a = {
            on_evt = function(_, ...)
                calls[#calls + 1] = { "a", table.pack(...) }
            end,
        }
        local b = {
            on_evt = function(_, ...)
                calls[#calls + 1] = { "b", table.pack(...) }
            end,
        }

        bus:on("tick", a, "on_evt")
        bus:on("tick", b, "on_evt")
        bus:emit("tick", 1, nil, "end")

        assert.are.equal(2, #calls)
        assert.are.equal("a", calls[1][1])
        assert.same(table.pack(1, nil, "end"), calls[1][2])
        assert.are.equal("b", calls[2][1])
        assert.same(table.pack(1, nil, "end"), calls[2][2])
    end)

    it("支持按句柄 off、按三元组 off 以及 off_target 清理并无残留引用", function()
        local bus = EventBus:new()
        local calls = {}
        local t1 = {
            m1 = function() calls[#calls + 1] = "t1.m1" end,
            m2 = function() calls[#calls + 1] = "t1.m2" end,
        }
        local t2 = {
            m1 = function() calls[#calls + 1] = "t2.m1" end,
        }

        local h1 = bus:on("e1", t1, "m1")
        bus:on("e1", t1, "m2")
        bus:on("e2", t1, "m1")
        bus:on("e1", t2, "m1")

        assert.is_true(bus:off(h1))
        assert.is_false(bus:off(h1))
        assert.is_false(bus:off(99999))
        assert.is_false(bus:off(nil))

        bus:emit("e1")
        assert.same({ "t1.m2", "t2.m1" }, calls)

        -- 三元组移除
        calls = {}
        assert.is_true(bus:off("e1", t2, "m1"))
        assert.is_false(bus:off("e1", t2, "m1"))
        bus:emit("e1")
        assert.same({ "t1.m2" }, calls)

        -- off_target 移除 t1 在所有事件上的监听
        calls = {}
        assert.are.equal(2, bus:off_target(t1))
        assert.are.equal(0, bus:off_target(t1))
        bus:emit("e1")
        bus:emit("e2")
        assert.same({}, calls)
        assert.is_nil(next(bus.listeners))
        assert.is_nil(next(bus.handles))
        assert.is_nil(next(bus.by_target))
    end)

    it("支持整数事件名且 off(handle) 与 off(event, target, method) 无歧义", function()
        local bus = EventBus:new()
        local count = 0
        local target = {
            handle = function() count = count + 1 end,
        }
        local h = bus:on(1001, target, "handle")
        bus:emit(1001)
        assert.are.equal(1, count)
        assert.is_true(bus:off(1001, target, "handle"))
        assert.is_false(bus:off(h))
        bus:emit(1001)
        assert.are.equal(1, count)
    end)

    it("emit 中途 off / off_target / clear 立即跳过后续监听者，中途 on 不干扰当前派发", function()
        local bus = EventBus:new()
        local order = {}
        local h2
        local t2 = {
            run = function() order[#order + 1] = "t2" end,
        }
        local t3 = {
            run = function() order[#order + 1] = "t3" end,
        }
        local t1 = {
            run = function()
                order[#order + 1] = "t1"
                bus:off(h2)
                bus:on("evt", t3, "run")
            end,
        }

        bus:on("evt", t1, "run")
        h2 = bus:on("evt", t2, "run")

        bus:emit("evt")
        assert.same({ "t1" }, order)

        -- 下一次 emit 时 t3 生效
        order = {}
        bus:emit("evt")
        assert.same({ "t1", "t3" }, order)

        -- emit 中途 clear 立即中止后续监听者
        order = {}
        local cleared = {
            run = function()
                order[#order + 1] = "clearer"
                bus:clear()
            end,
        }
        local skipped = {
            run = function() order[#order + 1] = "skipped" end,
        }
        bus:clear()
        bus:on("x", cleared, "run")
        bus:on("x", skipped, "run")
        bus:emit("x")
        assert.same({ "clearer" }, order)
    end)

    it("支持热修动态查找方法，并隔离回调异常与缺失方法", function()
        local Handler = class()
        function Handler:ctor()
            self.seen = {}
        end

        function Handler:on_msg(v)
            self.seen[#self.seen + 1] = "v1:" .. v
        end

        local obj = Handler:new()
        local bus = EventBus:new("custom_bus")
        bus:on("msg", obj, "on_msg")
        bus:emit("msg", "a")

        -- 模拟热修：原地替换类表方法
        function Handler:on_msg(v)
            self.seen[#self.seen + 1] = "v2:" .. v
        end

        bus:emit("msg", "b")
        assert.same({ "v1:a", "v2:b" }, obj.seen)

        -- 异常隔离：前面监听者抛错不阻断后续监听者
        local after_called = false
        local bad = {
            fail = function() error("listener boom") end,
        }
        local good = {
            ok = function() after_called = true end,
        }
        bus:on("err_evt", bad, "fail")
        bus:on("err_evt", good, "ok")
        bus:emit("err_evt")
        assert.is_true(after_called)
        assert.are.equal(1, #logs)
        assert.matches("^%[custom_bus%] fail 失败 error=.*listener boom", logs[1])

        -- 运行期方法被移除时记录失败日志而不崩
        local vanishing = {
            gone = function() end,
        }
        bus:on("vanish", vanishing, "gone")
        vanishing.gone = nil
        bus:emit("vanish")
        assert.are.equal(2, #logs)
        assert.matches("^%[custom_bus%] gone 失败 error=.*事件回调方法不存在", logs[2])
    end)

    it("支持嵌套 emit 并校验非法参数", function()
        local bus = EventBus:new()
        local trace = {}
        local rec = {
            outer = function(_, depth)
                trace[#trace + 1] = "enter:" .. depth
                if depth < 2 then
                    bus:emit("rec", depth + 1)
                end
                trace[#trace + 1] = "exit:" .. depth
            end,
        }
        bus:on("rec", rec, "outer")
        bus:emit("rec", 1)
        assert.same({ "enter:1", "enter:2", "exit:2", "exit:1" }, trace)

        assert.has_error(function() bus:on(nil, rec, "outer") end)
        assert.has_error(function() bus:on("x", "not_table", "outer") end)
        assert.has_error(function() bus:on("x", rec, "") end)
        assert.has_error(function() bus:on("x", rec, "missing_method") end)
        assert.has_error(function() bus:off_target("not_table") end)
    end)

    it("once 监听仅触发一次，递归重入 emit 也不重复触发且支持触发前 off", function()
        local bus = EventBus:new()
        local calls = {}
        local obj = {
            on_first = function(_, v)
                calls[#calls + 1] = "first:" .. tostring(v)
                bus:emit("level_up", "nested")
            end,
            on_always = function(_, v)
                calls[#calls + 1] = "always:" .. tostring(v)
            end,
            on_cancelled = function()
                calls[#calls + 1] = "should_not_run"
            end,
        }

        bus:once("level_up", obj, "on_first")
        bus:on("level_up", obj, "on_always")
        local h_cancel = bus:once("level_up", obj, "on_cancelled")
        assert.is_true(bus:off(h_cancel))

        bus:emit("level_up", 2)
        bus:emit("level_up", 3)
        assert.same({
            "first:2",
            "always:nested",
            "always:2",
            "always:3",
        }, calls)
    end)
end)
