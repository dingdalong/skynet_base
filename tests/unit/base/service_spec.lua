local Scope = require("testkit.modules")
local base_error = require("base_error")

describe("service", function()
    local scope, runtime, instance, result, logs, environment, waiting
    before_each(function()
        result, logs, waiting = nil, {}, {}
        scope = Scope.new({
            ["service"] = false,
            ["log"] = false,
            ["hotfix"] = { install_debug_command = function() end },
            skynet = {
                error = function(message) logs[#logs + 1] = message end,
                self = function() return 1 end,
                start = function(callback) callback() end,
                address = tostring,
                wait = function(co)
                    waiting[co] = true
                    coroutine.yield()
                end,
                wakeup = function(co)
                    if waiting[co] then
                        waiting[co] = nil
                        assert(coroutine.resume(co))
                    end
                end,
                retpack = function(...) result = table.pack(...) end,
            },
        })
        instance = {
            commands = { echo = true, failure = true },
            echo = function(_, context, ...) return context.source, ... end,
            failure = function() error("boom") end,
            close = function(self) self.closes = (self.closes or 0) + 1 end,
        }
        -- 单测不经过 Skynet loader，在独立环境提供服务名称。
        environment = setmetatable({ SERVICE_NAME = "test" }, { __index = _ENV })
        local path = assert(package.searchpath("service", package.path))
        package.loaded["service"] = assert(loadfile(path, "t", environment))()
        runtime = require("service"):new(instance)
    end)
    after_each(function() scope:restore() end)
    it("初始化前拒绝业务，初始化仅一次，按白名单提供上下文", function()
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 9 }, "echo"))
        assert.matches("^%[test%] dispatch 拒绝命令 command=echo state=created$", logs[1])
        assert.are.equal(base_error.succ, runtime:invoke({ source = 9 }, "init", {}))
        assert.are.equal("[test] init 服务就绪", logs[2])
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 9 }, "init", {}))
        assert.same(table.pack(base_error.succ, 8, nil, false),
            table.pack(runtime:invoke({ source = 8 }, "echo", nil, false)))
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "ctor"))
    end)
    it("分发捕获异常，异步消息不发送响应", function()
        runtime:invoke({ source = 9 }, "init", {})
        runtime:dispatch(1, 9, "failure")
        assert.same(table.pack(base_error.call_fail), result)
        assert.matches("^%[test%] failure 失败 error=.*boom", logs[2])
        result = nil
        runtime:dispatch(0, 9, "echo", 1)
        assert.is_nil(result)
    end)
    it("初始化期间拒绝业务命令直至就绪", function()
        instance.init = function() coroutine.yield() end
        local starting = coroutine.create(function() runtime:invoke({ source = 9 }, "init", {}) end)
        assert.is_true(coroutine.resume(starting))
        assert.are.equal("initializing", select(2, runtime:invoke({}, "status")))
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "echo"))
        assert.is_true(coroutine.resume(starting))
        assert.same(table.pack(base_error.succ, 8), table.pack(runtime:invoke({ source = 8 }, "echo")))
    end)
    it("关闭由所有者发起，重复调用仅释放一次", function()
        runtime:invoke({ source = 9 }, "init", {})
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "close"))
        runtime:invoke({ source = 9 }, "close")
        runtime:invoke({ source = 9 }, "close")
        assert.are.equal(1, instance.closes)
        assert.are.equal("closed", select(2, runtime:invoke({ source = 9 }, "status")))
    end)
    it("初始化异常使服务失败，仍可回收", function()
        instance.init = function() error("init failed") end
        runtime:dispatch(1, 9, "init", {})
        assert.are.equal("failed", runtime.state)
        assert.matches("^%[test%] init 失败 error=.*init failed", logs[1])
        runtime:invoke({ source = 9 }, "close")
        assert.are.equal(1, instance.closes)
    end)
    it("并发关闭先等待在途命令完成再调用 instance.close，并唤醒全部等待者", function()
        local events = {}
        instance.echo = function()
            events[#events + 1] = "echo_start"
            coroutine.yield()
            events[#events + 1] = "echo_end"
            error("late failure")
        end
        instance.close = function(self)
            events[#events + 1] = "close"
            self.closes = (self.closes or 0) + 1
        end
        runtime:invoke({ source = 9 }, "init", {})
        local handler = coroutine.create(function() runtime:dispatch(0, 8, "echo") end)
        assert.is_true(coroutine.resume(handler))
        assert.are.equal(1, runtime.active_commands)
        local first, second
        local a = coroutine.create(function() first = runtime:invoke({ source = 9 }, "close") end)
        local b = coroutine.create(function() second = runtime:invoke({ source = 9 }, "close") end)
        assert.is_true(coroutine.resume(a))
        assert.is_true(coroutine.resume(b))
        assert.is_nil(first)
        assert.is_nil(second)
        -- 在途命令尚未结束，绝不能提前调用 instance:close() 断开连接。
        assert.are.equal(0, instance.closes or 0)
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "echo"))
        assert.are.equal("closing", select(2, runtime:invoke({}, "status")))
        assert.is_true(coroutine.resume(handler))
        assert.are.equal(0, runtime.active_commands)
        assert.are.equal(base_error.succ, first)
        assert.are.equal(first, second)
        assert.are.equal(1, instance.closes)
        assert.same({ "echo_start", "echo_end", "close" }, events)
    end)
    it("关闭失败被当次等待者观察，允许所有者重试直至成功且成功后不再重复执行", function()
        local should_fail = true
        instance.close = function(self)
            self.closes = (self.closes or 0) + 1
            if should_fail then
                coroutine.yield()
                error("close failed")
            end
            return true
        end
        runtime:invoke({ source = 9 }, "init", {})
        local first, second
        local a = coroutine.create(function() first = runtime:invoke({ source = 9 }, "close") end)
        local b = coroutine.create(function() second = runtime:invoke({ source = 9 }, "close") end)
        assert.is_true(coroutine.resume(a))
        assert.is_true(coroutine.resume(b))
        assert.is_true(coroutine.resume(a))
        assert.are.equal(base_error.call_fail, first)
        assert.are.equal(first, second)
        assert.are.equal("failed", runtime.state)
        assert.are.equal(1, instance.closes)
        assert.matches("^%[test%] close 失败 error=.*close failed", logs[2])
        -- failed 态继续拒绝普通业务命令。
        assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "echo"))
        -- 故障恢复后，所有者再次调用 close 允许重新执行清理并进入永久 closed 态。
        should_fail = false
        local retry_code, retry_ok = runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.succ, retry_code)
        assert.is_true(retry_ok)
        assert.are.equal("closed", runtime.state)
        assert.are.equal(2, instance.closes)
        -- 成功后再次调用 close 直接返回成功，不再重复执行 instance:close()。
        local repeat_code, repeat_ok = runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.succ, repeat_code)
        assert.is_true(repeat_ok)
        assert.are.equal(2, instance.closes)
    end)
    it("关闭中初始化完成也不能恢复 ready", function()
        instance.init = function() coroutine.yield() end
        local init = coroutine.create(function() runtime:dispatch(0, 9, "init", {}) end)
        assert.is_true(coroutine.resume(init))
        local closing = coroutine.create(function() runtime:invoke({ source = 9 }, "close") end)
        assert.is_true(coroutine.resume(closing))
        assert.is_true(coroutine.resume(init))
        assert.are.equal("closed", runtime.state)
    end)
    it("关闭期间及关闭后只允许显式登记的资源收尾命令", function()
        local cleanups = 0
        instance.commands.cleanup = true
        instance.closing_commands = { cleanup = true }
        instance.cleanup = function() cleanups = cleanups + 1 end
        runtime:invoke({ source = 9 }, "init", {})
        runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.succ, runtime:invoke({}, "cleanup"))
        assert.are.equal(base_error.invalid_command, runtime:invoke({}, "echo"))
        assert.are.equal(1, cleanups)
    end)
    it("启动入口按模块加载主体，日志使用 loader 提供的服务名", function()
        local dispatch
        package.loaded["test.service"] = { new = function() return instance end }
        package.loaded["skynet"].dispatch = function(protocol, callback)
            assert.are.equal("lua", protocol)
            dispatch = callback
        end
        require("service").start("test.service")
        dispatch(1, 9, "init", {})
        assert.same(table.pack(base_error.succ, true), result)
        assert.are.equal("[test] init 服务就绪", logs[1])
        dispatch(1, 8, "echo", "value")
        assert.same(table.pack(base_error.succ, 8, "value"), result)
    end)
    it("公共入口按 SERVICE_NAME 加载主体并完成初始化和命令分发", function()
        local dispatch
        environment.SERVICE_NAME = "test.worker"
        package.loaded["test.worker"] = { new = function() return instance end }
        package.loaded["skynet"].dispatch = function(protocol, callback)
            assert.are.equal("lua", protocol)
            dispatch = callback
        end
        assert(loadfile("src/service/init.lua", "t", environment))()
        dispatch(1, 9, "init", {})
        assert.same(table.pack(base_error.succ, true), result)
        assert.are.equal("[test.worker] init 服务就绪", logs[1])
        dispatch(1, 8, "echo", "value")
        assert.same(table.pack(base_error.succ, 8, "value"), result)
    end)
    it("公共入口找不到服务主体时报告加载错误", function()
        environment.SERVICE_NAME = "__missing_service_fixture__"
        local ok, err = pcall(assert(loadfile("src/service/init.lua", "t", environment)))
        assert.is_false(ok)
        assert.matches("module '__missing_service_fixture__' not found", err)
    end)
    it("真实 loader 按配置优先加载独立和内置入口，业务服务使用公共入口", function()
        local function load_config(path)
            local cfg = {}
            local current = "./"
            local function include(filename)
                local last = current
                local dir, name = filename:match("(.*/)(.*)")
                if dir then
                    current = dir:sub(1, 1) == "/" and dir or (current .. dir)
                else
                    name = filename
                end
                assert(loadfile(current .. name, "t", cfg))()
                current = last
            end
            setmetatable(cfg, { __index = { include = include } })
            include(path)
            setmetatable(cfg, nil)
            return cfg
        end
        for _, case in ipairs({
            { "etc/config.path", {
                clusteragent = "./src/clusteragent.lua",
                clustersender = "./src/clustersender.lua",
                launcher = "./3rd/skynet/service/launcher.lua",
                debug_console = "./3rd/skynet/service/debug_console.lua",
                ["database.base"] = "./src/service/init.lua",
            } },
            { "tests/integration/service_runtime.config", {
                service_runtime = "./tests/integration/service_runtime.lua",
                runtime_worker = "./src/service/init.lua",
            } },
            { "tests/integration/shutdown_runtime.config", {
                shutdown_runtime = "./tests/integration/shutdown_runtime.lua",
                shutdown_worker = "./src/service/init.lua",
                debug_console = "./3rd/skynet/service/debug_console.lua",
            } },
        }) do
            local config = load_config(case[1])
            for name, expected in pairs(case[2]) do
                local selected
                -- 使用真实文件和 loader 解析顺序，仅截住入口执行以隔离 Skynet VM。
                local loader_environment = setmetatable({
                    LUA_SERVICE = config.luaservice,
                    LUA_PATH = config.lua_path,
                    LUA_CPATH = config.lua_cpath,
                    LUA_PRELOAD = false,
                    package = {},
                    _G = {},
                    loadfile = function(path)
                        local chunk, err = loadfile(path)
                        if chunk then return function() selected = path end end
                        return nil, err
                    end,
                    require = function(module_name)
                        assert.are.equal("skynet.require", module_name)
                        return { require = function() end }
                    end,
                }, { __index = _ENV })
                assert(loadfile("3rd/skynet/lualib/loader.lua", "t", loader_environment))(name)
                assert.are.equal(expected, selected)
                assert.are.equal(name, loader_environment.SERVICE_NAME)
            end
        end
    end)

    it("初始化时可选应用 etc.cfg.runtime.log_level，并允许 params.log_level 覆盖", function()
        local log = require("log")
        assert.are.equal("info", log.get_level())

        package.loaded["etc.cfg"] = { runtime = { log_level = "warn" } }
        assert.are.equal(base_error.succ, runtime:invoke({ source = 9 }, "init", {}))
        assert.are.equal("warn", log.get_level())
        assert.same({}, logs)

        local second = require("service"):new(instance)
        assert.are.equal(base_error.succ, second:invoke({ source = 9 }, "init", { log_level = "debug" }))
        assert.are.equal("debug", log.get_level())
    end)

    it("内建 set_log_level 命令可切换日志级别，并允许服务自定义覆盖", function()
        local log = require("log")
        runtime:invoke({ source = 9 }, "init", {})
        local code, payload = runtime:invoke({ source = 8 }, "set_log_level", "debug")
        assert.are.equal(base_error.succ, code)
        assert.same({ ok = true, level = "debug" }, payload)
        assert.are.equal("debug", log.get_level())

        runtime:dispatch(1, 8, "set_log_level", "invalid_level")
        assert.same(table.pack(base_error.call_fail), result)

        local custom_calls = {}
        instance.commands.set_log_level = true
        instance.set_log_level = function(_, context, level)
            custom_calls[#custom_calls + 1] = { context.source, level }
            return { custom = true, level = level }
        end
        local custom_code, custom_payload = runtime:invoke({ source = 7 }, "set_log_level", "warn")
        assert.are.equal(base_error.succ, custom_code)
        assert.same({ custom = true, level = "warn" }, custom_payload)
        assert.same({ { 7, "warn" } }, custom_calls)
    end)

    it("内建 metrics 统计命令耗时、错误与未知命令归桶，支持 hpc/now 与可选 Skynet 统计", function()
        local Metrics = require("helper.metrics")
        local hpc_ns = 1000000000
        package.loaded["skynet"].hpc = function()
            return hpc_ns
        end
        package.loaded["skynet"].mqlen = function()
            return 5
        end
        package.loaded["skynet"].task = function()
            return 12
        end
        package.loaded["skynet"].stat = function(what)
            if what == "cpu" then
                return 1.25
            end
            if what == "message" then
                return 42
            end
            return 0
        end
        instance.echo = function(_, context, ...)
            hpc_ns = hpc_ns + 25000000
            return context.source, ...
        end

        runtime:invoke({ source = 9 }, "init", {})
        runtime:invoke({ source = 8 }, "echo", "a")
        runtime:invoke({ source = 8 }, "echo", "b")
        runtime:invoke({ source = 8 }, "unknown_one")
        runtime:invoke({ source = 8 }, "unknown_two")
        runtime:dispatch(1, 8, "failure")

        local code, families = runtime:invoke({ source = 8 }, "metrics")
        assert.are.equal(base_error.succ, code)

        local by_name = {}
        for _, family in ipairs(families) do
            by_name[family.name] = family
        end

        local cmd_counts = {}
        for _, sample in ipairs(by_name.skynet_service_commands_total.samples) do
            assert.are.equal("test", sample.labels.service)
            cmd_counts[sample.labels.command] = sample.value
        end
        assert.are.equal(1, cmd_counts.init)
        assert.are.equal(2, cmd_counts.echo)
        assert.are.equal(1, cmd_counts.failure)
        assert.are.equal(2, cmd_counts.__unknown__)
        assert.is_nil(cmd_counts.unknown_one)
        assert.is_nil(cmd_counts.unknown_two)

        local echo_duration
        for _, sample in ipairs(by_name.skynet_service_command_duration_seconds_sum.samples) do
            if sample.labels.command == "echo" then
                echo_duration = sample.value
            end
        end
        assert.is_true(math.abs(echo_duration - 0.05) < 1e-9)
        assert.are.equal(1, by_name.skynet_service_errors_total.samples[1].value)
        assert.are.equal(0, by_name.skynet_service_active_commands.samples[1].value)
        assert.is_true(by_name.skynet_service_memory_bytes.samples[1].value > 0)
        assert.are.equal(5, by_name.skynet_service_mqlen.samples[1].value)
        assert.are.equal(12, by_name.skynet_service_tasks.samples[1].value)
        assert.are.equal(1.25, by_name.skynet_service_cpu_seconds_total.samples[1].value)
        assert.are.equal(42, by_name.skynet_service_messages_total.samples[1].value)
        assert.are.equal("counter", by_name.skynet_service_cpu_seconds_total.type)
        assert.are.equal("counter", by_name.skynet_service_messages_total.type)

        local rendered = Metrics.render(families)
        assert.matches('skynet_service_commands_total{command="__unknown__",service="test"} 2', rendered, 1, true)
        assert.matches('skynet_service_errors_total{service="test"} 1', rendered, 1, true)
    end)

    it("metrics 在缺少 skynet.hpc 时回退 skynet.now，并支持在途命令与钩子合并", function()
        local Metrics = require("helper.metrics")
        local now_ticks = 100
        package.loaded["skynet"].now = function()
            return now_ticks
        end

        local hook_calls = 0
        instance.metrics = function(_, service_label)
            hook_calls = hook_calls + 1
            local reg = Metrics:new({ service = service_label })
            reg:define("custom_jobs_total", "counter", "Custom jobs processed")
            reg:inc("custom_jobs_total", nil, 7)
            return reg
        end

        -- 未就绪时不调用实例 metrics 钩子，仅返回内建指标。
        local pre_code, pre_families = runtime:invoke({ source = 8 }, "metrics")
        assert.are.equal(base_error.succ, pre_code)
        assert.are.equal(0, hook_calls)
        for _, family in ipairs(pre_families) do
            assert.are_not.equal("custom_jobs_total", family.name)
            assert.are_not.equal("skynet_service_mqlen", family.name)
            assert.are_not.equal("skynet_service_tasks", family.name)
            assert.are_not.equal("skynet_service_cpu_seconds_total", family.name)
            assert.are_not.equal("skynet_service_messages_total", family.name)
        end

        instance.echo = function()
            now_ticks = now_ticks + 15
            coroutine.yield()
            return "ok"
        end
        runtime:invoke({ source = 9 }, "init", {})

        local worker = coroutine.create(function()
            runtime:invoke({ source = 8 }, "echo")
        end)
        assert.is_true(coroutine.resume(worker))

        local mid_code, mid_families = runtime:invoke({ source = 8 }, "metrics", { service = ".worker_1" })
        assert.are.equal(base_error.succ, mid_code)
        assert.are.equal(1, hook_calls)

        local by_name = {}
        for _, family in ipairs(mid_families) do
            by_name[family.name] = family
        end
        assert.are.equal(1, by_name.skynet_service_active_commands.samples[1].value)
        assert.are.equal(".worker_1", by_name.skynet_service_active_commands.samples[1].labels.service)
        assert.are.equal(7, by_name.custom_jobs_total.samples[1].value)
        assert.are.equal(".worker_1", by_name.custom_jobs_total.samples[1].labels.service)

        assert.is_true(coroutine.resume(worker))

        -- 实例钩子返回导出数组同样正确合并，且使用 skynet.now 计算耗时。
        instance.metrics = function()
            return {
                {
                    name = "custom_queue_depth",
                    type = "gauge",
                    help = "Queue depth",
                    samples = { { labels = { service = "test" }, value = 3 } },
                },
            }
        end
        local post_code, post_families = runtime:invoke({ source = 8 }, "metrics")
        assert.are.equal(base_error.succ, post_code)
        local post_map = {}
        for _, family in ipairs(post_families) do
            post_map[family.name] = family
        end
        assert.are.equal(3, post_map.custom_queue_depth.samples[1].value)
        local echo_duration
        for _, sample in ipairs(post_map.skynet_service_command_duration_seconds_sum.samples) do
            if sample.labels.command == "echo" then
                echo_duration = sample.value
            end
        end
        assert.is_true(math.abs(echo_duration - 0.15) < 1e-9)
    end)

    it("服务声明自定义 metrics 命令时让位给实例自身实现", function()
        instance.commands.metrics = true
        instance.metrics = function(_, context, opts)
            return { custom = true, source = context.source, opts = opts }
        end
        runtime:invoke({ source = 9 }, "init", {})
        local code, payload = runtime:invoke({ source = 42 }, "metrics", { timeout_ticks = 50 })
        assert.are.equal(base_error.succ, code)
        assert.same({ custom = true, source = 42, opts = { timeout_ticks = 50 } }, payload)
    end)

    it("业务异常保留完整原始调用栈并归零计数，同时保留含尾部 nil 的多返回值（B-03）", function()
        local function inner_buggy_helper()
            error("deep_boom")
        end
        instance.commands.deep_fail = true
        instance.deep_fail = function()
            inner_buggy_helper()
        end
        instance.commands.multi_nil = true
        instance.multi_nil = function()
            return nil, "mid", nil
        end

        runtime:invoke({ source = 9 }, "init", {})

        -- 1. 深层业务异常保留原始调用栈（含 inner_buggy_helper 帧），且正确释放 active_commands 与记录错误计数。
        runtime:dispatch(1, 8, "deep_fail")
        assert.same(table.pack(base_error.call_fail), result)
        assert.are.equal(0, runtime.active_commands)
        assert.are.equal(1, runtime.error_count)
        assert.matches("deep_boom", logs[#logs])
        assert.matches("inner_buggy_helper", logs[#logs])

        -- 2. 含嵌入与尾部 nil 的多返回值经 dispatch 完整透传至 retpack，不截断参数个数。
        runtime:dispatch(2, 8, "multi_nil")
        assert.are.equal(4, result.n)
        assert.are.equal(base_error.succ, result[1])
        assert.is_nil(result[2])
        assert.are.equal("mid", result[3])
        assert.is_nil(result[4])
    end)

    it("begin_close 在进入 closing 后、等待在途命令前调用，可提前打断长命令", function()
        local events = {}
        local interrupted = false
        instance.echo = function()
            events[#events + 1] = "echo_start"
            coroutine.yield()
            events[#events + 1] = interrupted and "echo_interrupted" or "echo_normal"
            return "done"
        end
        instance.begin_close = function()
            events[#events + 1] = "begin_close"
            -- 调用 begin_close 时已进入 closing，新业务命令必须已被拒绝。
            assert.are.equal("closing", runtime.state)
            assert.are.equal(base_error.invalid_command, runtime:invoke({ source = 8 }, "echo"))
            interrupted = true
        end
        instance.close = function(self)
            events[#events + 1] = "close"
            self.closes = (self.closes or 0) + 1
            return true
        end

        runtime:invoke({ source = 9 }, "init", {})
        local handler = coroutine.create(function() runtime:dispatch(0, 8, "echo") end)
        assert.is_true(coroutine.resume(handler))

        local close_code
        local closer = coroutine.create(function() close_code = runtime:invoke({ source = 9 }, "close") end)
        assert.is_true(coroutine.resume(closer))
        assert.is_true(interrupted)
        assert.is_nil(close_code)
        assert.are.equal(0, instance.closes or 0)

        assert.is_true(coroutine.resume(handler))
        assert.are.equal(base_error.succ, close_code)
        assert.are.equal("closed", runtime.state)
        assert.same({ "echo_start", "begin_close", "echo_interrupted", "close" }, events)
    end)

    it("begin_close 报错仅记录日志且不影响关服；关服失败后重试会再次调用", function()
        local begin_calls = 0
        local should_fail_close = true
        instance.begin_close = function()
            begin_calls = begin_calls + 1
            if begin_calls == 1 then
                error("begin_close_boom")
            end
        end
        instance.close = function(self)
            self.closes = (self.closes or 0) + 1
            if should_fail_close then
                return false
            end
            return true
        end

        runtime:invoke({ source = 9 }, "init", {})
        local first_code, first_ok = runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.call_fail, first_code)
        assert.is_false(first_ok)
        assert.are.equal(1, begin_calls)
        assert.are.equal(1, instance.closes)
        assert.matches("%[test%] begin_close 失败 error=.*begin_close_boom", logs[2])

        should_fail_close = false
        local retry_code, retry_ok = runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.succ, retry_code)
        assert.is_true(retry_ok)
        assert.are.equal(2, begin_calls)
        assert.are.equal(2, instance.closes)

        -- 进入 closed 后不再重复调用 begin_close 或 close。
        local again_code, again_ok = runtime:invoke({ source = 9 }, "close")
        assert.are.equal(base_error.succ, again_code)
        assert.is_true(again_ok)
        assert.are.equal(2, begin_calls)
        assert.are.equal(2, instance.closes)
    end)
end)
