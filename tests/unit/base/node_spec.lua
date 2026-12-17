local Scope = require("testkit.modules")
local base_error = require("base_error")

describe("node", function()
    local scope, instance, runtime, start, dispatch, environment, result, start_services
    local launched, calls, named, failure, now, forks, exits, logs, debug_installed, watcher, files, waiting
    before_each(function()
        instance, runtime, start, dispatch, result = nil, nil, nil, nil, nil
        launched, calls, named, forks, exits, logs, waiting = {}, {}, {}, {}, {}, {}, {}
        files = {
            ["/ctrl/skynet-hotfix"] = "stale\nsrc/old.lua\n",
            ["/ctrl/skynet-stop"] = "",
        }
        failure, now, debug_installed = nil, 0, false
        watcher = {
            closed = false,
            apply = function(self, paths)
                self.requested = paths
                return "ok", "已生效 files=" .. table.concat(paths, ",")
            end,
            close = function(self)
                if not self.closed then
                    assert.are.equal(#instance.services, #calls)
                end
                self.closed = true
            end,
        }
        local skynet = {
            error = function(message) logs[#logs + 1] = message end,
            self = function() return 1 end,
            address = tostring,
            register = function(name) named[name] = 1 end,
            start = function(callback) start = callback end,
            dispatch = function(protocol, callback)
                assert.are.equal("lua", protocol)
                dispatch = callback
            end,
            retpack = function(...) result = table.pack(...) end,
            fork = function(callback) forks[#forks + 1] = callback end,
            sleep = function() if coroutine.isyieldable() then coroutine.yield() end end,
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
            now = function() return now end,
            newservice = function(name, ...)
                assert.is_true(debug_installed)
                assert.is_function(dispatch)
                assert.is_true(runtime.state == "initializing")
                local address = 10 + #launched
                launched[#launched + 1] = { name, ... }
                return address
            end,
            name = function(name, address) named[name] = address end,
            localname = function(name) return named[name] end,
            request = function()
                local requests = {}
                return {
                    add = function(_, request) requests[#requests + 1] = request end,
                    select = function()
                        local index = 0
                        return function()
                            index = index + 1
                            local request = requests[index]
                            if request then
                                local call = package.loaded.rpc.call_no_timeout
                                return request, { call(request[1], request[3], request[4]) }
                            end
                        end
                    end,
                }
            end,
            kill = function(address)
                for name, value in pairs(named) do
                    if value == address then named[name] = nil end
                end
            end,
        }
        scope = Scope.new({
            ["node"] = false,
            ["service"] = false,
            ["log"] = false,
            ["hotfix"] = { install_debug_command = function() debug_installed = true end },
            ["helper.hotfix_watch"] = {
                new = function(_, node_instance)
                    assert.are.equal(instance, node_instance)
                    assert.are.equal(#instance.services, #calls)
                    return watcher
                end,
            },
            ["skynet.manager"] = skynet,
            ["skynet.memory"] = false,
            skynet = skynet,
            ["rpc"] = {
                call_no_timeout = function(address, command, params)
                    calls[#calls + 1] = { address, command, params }
                    if command == "init" and address == failure then return base_error.call_fail end
                    return base_error.succ, true
                end,
            },
            ["etc.cfg"] = {
                runtime = { control_dir = "/ctrl" },
            },
        })
        -- 节点与服务运行时使用同一 loader 上下文，避免修改测试全局环境。
        environment = setmetatable({
            SERVICE_NAME = "main",
            os = {
                exit = function(code) exits[#exits + 1] = code end,
                remove = function(path)
                    local existed = files[path] ~= nil
                    files[path] = nil
                    return existed or nil
                end,
                rename = function(from, to)
                    files[to] = assert(files[from])
                    files[from] = nil
                    return true
                end,
            },
            io = {
                open = function(path, mode)
                    if mode:sub(1, 1) == "r" then
                        local content = files[path]
                        return content and { read = function() return content end, close = function() return true end }
                    end
                    local chunks = {}
                    return {
                        write = function(handle, ...)
                            for _, chunk in ipairs({ ... }) do chunks[#chunks + 1] = chunk end
                            return handle
                        end,
                        close = function()
                            files[path] = table.concat(chunks)
                            return true
                        end,
                    }
                end,
            },
        }, { __index = _ENV })
        local path = assert(package.searchpath("service", package.path))
        local Service = assert(loadfile(path, "t", environment))()
        package.loaded["service"] = Service
        local construct = Service.new
        Service.new = function(class_table, node_instance)
            instance = node_instance
            runtime = construct(class_table, node_instance)
            return runtime
        end
        local node_path = assert(package.searchpath("node", package.path))
        package.loaded["node"] = assert(loadfile(node_path, "t", environment))()
        start_services = function(node_instance)
            node_instance:launch("database", 1, nil, ".database")
            local workers = node_instance:launch("worker", 2)
            local coordinators = node_instance:launch("coordinator", 1, { workers = workers })
            local transports = node_instance:launch("transport", 1)
            node_instance:launch("entry", 1, { coordinators = coordinators, transports = transports }, ".entry")
        end
        require("node").init(function(node_instance) start_services(node_instance) end)
    end)
    after_each(function() scope:restore() end)

    it("默认启用控制文件、不启动调试控制台，并按逆序单阶段关闭业务服务", function()
        start()
        assert.same({ { "database" }, { "worker" }, { "worker" },
            { "coordinator" }, { "transport" }, { "entry" } }, launched)
        assert.are.equal("", files["/ctrl/skynet-ready"])
        assert.is_nil(files["/ctrl/skynet-hotfix"])
        assert.is_nil(files["/ctrl/skynet-stop"])
        assert.same({ workers = { 11, 12 } }, calls[4][3])
        assert.same({ coordinators = { 13 }, transports = { 14 } }, calls[6][3])
        assert.are.equal(1, named[".main"])
        assert.are.equal(10, named[".database"])
        assert.are.equal(11, named[".worker_1"])
        assert.are.equal(15, named[".entry"])
        assert.are.equal("ready", runtime.state)
        assert.are.equal(1, runtime.owner)
        assert.are.equal(0, runtime.active_commands)
        assert.are.equal(require("node").Node, getmetatable(instance))
        assert.are.equal("[main] init 服务就绪", logs[#logs])
        assert.is_true(instance:close())
        assert.is_nil(files["/ctrl/skynet-ready"])
        assert.is_true(instance:close())
        assert.is_true(watcher.closed)
        local closed = {}
        for _, call in ipairs(calls) do
            if call[2] == "close" then closed[#closed + 1] = call[1] end
        end
        assert.same({ 15, 14, 13, 12, 11, 10 }, closed)
        for _, service in ipairs(instance.services) do
            assert.is_true(service.closed)
        end
        assert.same({}, exits)
    end)

    it("配置 debug_console_port 时启动 skynet_console 且不加入 services 列表，支持 list_services", function()
        package.loaded["etc.cfg"].runtime.debug_console_port = 18001
        start()
        assert.same({ "skynet_console", "127.0.0.1", 18001, "registry=.main" }, launched[1])
        assert.are.equal(6, #instance.services)
        for _, service in ipairs(instance.services) do
            assert.are_not.equal("skynet_console", service.name)
        end

        dispatch(1, 9, "list_services")
        assert.are.equal(base_error.succ, result[1])
        local map = result[2]
        assert.are.equal(".main", map["1"])
        for _, service in ipairs(instance.services) do
            assert.are.equal(service.name, map[tostring(service.address)])
        end
    end)

    it("启动回调异常仍回收其已创建服务并退出失败码", function()
        start_services = function(node_instance)
            node_instance:launch("worker", 1)
            error("startup callback failed", 0)
        end
        start()
        assert.matches("^%[main%] init 失败 error=.*startup callback failed", logs[1])
        assert.is_true(instance.services[1].closed)
        assert.is_nil(files["/ctrl/skynet-ready"])
        assert.same({ 1 }, exits)
    end)

    it("批量服务使用编号，单实例可指定注册名并允许空服务池", function()
        start_services = function(node_instance)
            assert.same({}, node_instance:launch("unused", 0))
            local ok, err = pcall(function()
                node_instance:launch("worker", 2, {}, ".worker")
            end)
            assert.is_false(ok)
            assert.matches("显式服务名仅支持单实例", err)
            node_instance:launch("worker", 1)
            node_instance:launch("another_worker", 1, { enabled = true }, ".worker")
        end
        start()
        assert.are.equal(10, named[".worker_1"])
        assert.are.equal(11, named[".worker"])
        assert.same({ 11, "init", { enabled = true } }, calls[2])
        assert.are.equal("ready", runtime.state)
    end)

    it("节点业务启动回调必须可调用", function()
        local ok, err = pcall(function() require("node").init({}) end)
        assert.is_false(ok)
        assert.matches("节点启动回调必须是 function", err)
    end)

    it("部分初始化失败记录错误并回收已创建服务后退出", function()
        failure = 13
        start()
        assert.matches("^%[main%] init 失败 error=.*初始化服务失败: %.coordinator_1", logs[1])
        assert.is_true(instance.services[4].closed)
        assert.are.equal(4, #launched)
        local closed = {}
        for _, call in ipairs(calls) do
            if call[2] == "close" then closed[#closed + 1] = call[1] end
        end
        assert.same({ 13, 12, 11, 10 }, closed)
        assert.same({ 1 }, exits)
    end)

    it("启动清理失败继续回收其余服务并退出失败码", function()
        failure = 13
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" and address == 13 then return base_error.call_fail end
            return original_call(address, command, ...)
        end
        start()
        assert.are.equal("failed", instance.state)
        assert.is_true(instance.services[1].closed)
        assert.is_false(instance.services[4].closed)
        assert.same({ 1 }, exits)
    end)

    it("慢初始化和慢清理都等待实际完成", function()
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(...)
            now = now + 4000
            return original_call(...)
        end
        start()
        assert.is_true(instance:close())
        assert.are.equal(48000, now)
        assert.are.equal(12, #calls)
        assert.same({}, exits)
    end)

    it("状态查询汇总业务服务，区分失败和无响应", function()
        start()
        local requests = {}
        package.loaded["skynet"].request = function()
            return {
                add = function(_, request) requests[#requests + 1] = request end,
                select = function(_, timeout)
                    assert.are.equal(300, timeout)
                    local index = 0
                    local responses = { { base_error.succ, "ready" }, { base_error.call_fail }, false }
                    return function()
                        index = index + 1
                        if index <= 3 then return requests[index], responses[index] end
                    end
                end,
            }
        end
        dispatch(1, 9, "status")
        assert.same({ { 10, "lua", "status", n = 3 }, { 11, "lua", "status", n = 3 }, { 12, "lua", "status", n = 3 },
            { 13, "lua", "status", n = 3 }, { 14, "lua", "status", n = 3 },
            { 15, "lua", "status", n = 3 } }, requests)
        assert.same(table.pack(base_error.succ, table.concat({
            ".database 10 ready", ".worker_1 11 failed", ".worker_2 12 failed", ".coordinator_1 13 unavailable",
            ".transport_1 14 unavailable", ".entry 15 unavailable",
        }, "\n")), result)
    end)

    it("关闭失败立即停止并保留后续依赖，人工重试时跳过已关闭服务继续完成", function()
        start()
        local fail_addr = 13
        local close_calls = {}
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" then
                close_calls[#close_calls + 1] = address
                if address == fail_addr then
                    return base_error.call_fail, false
                end
            end
            return original_call(address, command, ...)
        end
        -- 首次关服：15、14 关闭成功；13 失败后立即停止，12、11、10（底层依赖）保持未关闭。
        assert.is_false(instance:close())
        assert.is_nil(files["/ctrl/skynet-ready"])
        assert.are.equal("failed", instance.state)
        assert.same({ 15, 14, 13 }, close_calls)
        assert.is_true(instance.services[6].closed)
        assert.is_true(instance.services[5].closed)
        assert.is_false(instance.services[4].closed)
        assert.is_nil(instance.services[3].closed)
        assert.is_nil(instance.services[2].closed)
        assert.is_nil(instance.services[1].closed)
        -- 故障恢复后再次关服：跳过已关闭的 15、14，从 13 继续并关闭剩余依赖 12、11、10。
        fail_addr = nil
        assert.is_true(instance:close())
        assert.are.equal("closed", instance.state)
        assert.same({ 15, 14, 13, 13, 12, 11, 10 }, close_calls)
        for _, service in ipairs(instance.services) do
            assert.is_true(service.closed)
        end
    end)

    it("关服失败不退出进程且允许通过 shutdown 与控制文件再次触发直至成功退出", function()
        start()
        local should_fail = true
        local close_calls = {}
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" then
                close_calls[#close_calls + 1] = address
                if should_fail and address == 12 then
                    return base_error.call_fail, false
                end
            end
            return original_call(address, command, ...)
        end

        local loop = coroutine.create(forks[1])
        files["/ctrl/skynet-stop"] = ""
        assert.is_true(coroutine.resume(loop))
        assert.are.equal("suspended", coroutine.status(loop))
        assert.is_true(instance.shutdown_started)
        assert.are.equal(2, #forks)

        -- 第 1 次 shutdown 失败：不调 os.exit、复位 shutdown_started、保留 failed 状态与未关闭依赖。
        forks[2]()
        assert.same({}, exits)
        assert.are.equal("failed", instance.state)
        assert.is_false(instance.shutdown_started)
        assert.is_nil(instance.services[1].closed)
        assert.same({ 15, 14, 13, 12 }, close_calls)

        -- failed 态不再响应热修请求，但控制文件轮询仍可再次受理 skynet-stop。
        files["/ctrl/skynet-hotfix"] = "token-blocked\nsrc/service/a.lua\n"
        assert.is_true(coroutine.resume(loop))
        assert.is_nil(watcher.requested)

        -- 故障恢复后再次写入 skynet-stop：从 12 继续并正常 exit(0)。
        should_fail = false
        files["/ctrl/skynet-stop"] = ""
        assert.is_true(coroutine.resume(loop))
        assert.are.equal(3, #forks)
        forks[3]()
        assert.are.equal("closed", instance.state)
        assert.same({ 0 }, exits)
        assert.same({ 15, 14, 13, 12, 12, 11, 10 }, close_calls)
        -- 节点 closed 后轮询协程自然结束。
        assert.is_true(coroutine.resume(loop))
        assert.are.equal("dead", coroutine.status(loop))
    end)

    it("Node:close 自身抛异常时释放状态与锁、唤醒等待者并允许再次人工关服", function()
        start()
        local should_throw = true
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" and address == 14 and should_throw then
                coroutine.yield()
                error("rpc exploded", 0)
            end
            return original_call(address, command, ...)
        end

        -- 1. 并发 close 等待者在抛异常时不被永久挂死，且节点转 failed 态。
        local waiter_res
        local a_ok, a_err
        local a = coroutine.create(function()
            a_ok, a_err = pcall(instance.close, instance)
        end)
        local b = coroutine.create(function()
            waiter_res = instance:close()
        end)
        assert.is_true(coroutine.resume(a))
        assert.is_true(coroutine.resume(b))
        assert.are.equal("closing", instance.state)
        assert.is_nil(waiter_res)
        assert.is_true(coroutine.resume(a))
        assert.is_false(a_ok)
        assert.matches("rpc exploded", tostring(a_err))
        assert.is_false(waiter_res)
        assert.are.equal("failed", instance.state)
        assert.is_nil(instance.close_attempt)

        -- 2. shutdown 路径遇到 close 抛异常时同样复位 shutdown_started，不强退且允许人工再次关服成功。
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" and address == 14 and should_throw then
                error("shutdown exploded", 0)
            end
            return original_call(address, command, ...)
        end
        dispatch(1, 9, "shutdown")
        assert.is_true(instance.shutdown_started)
        assert.are.equal(2, #forks)
        forks[2]()
        assert.same({}, exits)
        assert.are.equal("failed", instance.state)
        assert.is_false(instance.shutdown_started)
        assert.is_nil(instance.close_attempt)
        assert.matches("优雅关服异常.*shutdown exploded", logs[#logs])

        should_throw = false
        dispatch(1, 9, "shutdown")
        assert.are.equal(3, #forks)
        forks[3]()
        assert.are.equal("closed", instance.state)
        assert.same({ 0 }, exits)
        for _, service in ipairs(instance.services) do
            assert.is_true(service.closed)
        end
    end)

    it("关服在 fork 前防重入并按清理结果退出", function()
        start()
        dispatch(1, 9, "shutdown")
        assert.same(table.pack(base_error.succ, true), result)
        dispatch(1, 9, "shutdown")
        assert.is_true(instance.shutdown_started)
        -- forks[1] 是控制文件轮询协程，forks[2] 是 shutdown 协程。
        assert.are.equal(2, #forks)
        forks[2]()
        assert.same({ 0 }, exits)
    end)

    it("并发 close 通过 wait/wakeup 等待同一次关闭结果", function()
        start()
        local original_call = package.loaded["rpc"].call_no_timeout
        local yielded = false
        package.loaded["rpc"].call_no_timeout = function(...)
            if not yielded then
                yielded = true
                coroutine.yield()
            end
            return original_call(...)
        end
        local first, second
        local a = coroutine.create(function() first = instance:close() end)
        local b = coroutine.create(function() second = instance:close() end)
        assert.is_true(coroutine.resume(a))
        assert.is_true(coroutine.resume(b))
        assert.is_nil(first)
        assert.is_nil(second)
        assert.is_true(coroutine.resume(a))
        assert.is_true(first)
        assert.is_true(second)
    end)

    it("按请求文件热修并回显请求编号，关服完成后结束轮询", function()
        start()
        files["/ctrl/skynet-hotfix"] = "token-1\nsrc/service/a.lua\n../skynet_base/src/lualib/b.lua\n"
        local loop = coroutine.create(forks[1])
        assert.is_true(coroutine.resume(loop))
        assert.same({ "src/service/a.lua", "../skynet_base/src/lualib/b.lua" }, watcher.requested)
        assert.is_nil(files["/ctrl/skynet-hotfix"])
        assert.is_nil(files["/ctrl/skynet-hotfix-result.tmp"])
        assert.are.equal("token-1\nok\n已生效 files=src/service/a.lua,../skynet_base/src/lualib/b.lua\n",
            files["/ctrl/skynet-hotfix-result"])
        files["/ctrl/skynet-stop"] = ""
        assert.is_true(coroutine.resume(loop))
        assert.is_true(instance.shutdown_started)
        forks[2]()
        assert.are.equal("closed", instance.state)
        assert.is_true(coroutine.resume(loop))
        assert.are.equal("dead", coroutine.status(loop))
    end)

    it("缺少文件列表的请求直接返回拒绝，不触发热修", function()
        start()
        files["/ctrl/skynet-hotfix"] = "token-2\n"
        assert.is_true(coroutine.resume(coroutine.create(forks[1])))
        assert.is_nil(watcher.requested)
        assert.are.equal("token-2\nrejected\n热修请求缺少请求编号或文件列表\n", files["/ctrl/skynet-hotfix-result"])
    end)

    it("写回结果失败只记录日志，轮询继续处理关服", function()
        start()
        files["/ctrl/skynet-hotfix"] = "token-3\nsrc/service/a.lua\n"
        environment.os.rename = function() return nil, "磁盘已满" end
        local loop = coroutine.create(forks[1])
        assert.is_true(coroutine.resume(loop))
        assert.matches("%[main%] answer_hotfix_request 失败 error=.*磁盘已满", logs[#logs])
        files["/ctrl/skynet-stop"] = ""
        assert.is_true(coroutine.resume(loop))
        assert.is_true(instance.shutdown_started)
    end)

    it("批量启动多实例注入浅拷贝 index 且不修改原始参数，launch_indexed 对单实例也注入 index", function()
        local shared = { mode = "pool" }
        start_services = function(node_instance)
            node_instance:launch("worker", 2, shared)
            node_instance:launch_indexed("solo", 1, shared)
        end
        start()
        assert.same({ mode = "pool" }, shared)
        assert.same({ mode = "pool", index = 1 }, calls[1][3])
        assert.same({ mode = "pool", index = 2 }, calls[2][3])
        assert.same({ mode = "pool", index = 1 }, calls[3][3])
    end)

    it("节点启动时应用 etc.cfg.runtime.log_level", function()
        package.loaded["etc.cfg"].runtime.log_level = "debug"
        start()
        assert.are.equal("debug", require("log").get_level())
    end)

    it("metrics 命令并行聚合服务指标、跳过调用方并标记 up/down 状态", function()
        local Metrics = require("helper.metrics")
        package.loaded["skynet.memory"] = {
            total = function()
                return 65536
            end,
        }
        start()

        local requests = {}
        local used_timeout
        package.loaded["skynet"].request = function()
            return {
                add = function(_, request)
                    requests[#requests + 1] = request
                end,
                select = function(_, timeout)
                    used_timeout = timeout
                    local index = 0
                    local reg_db = Metrics:new({ service = ".database" })
                    reg_db:define("skynet_service_memory_bytes", "gauge", "Lua VM memory usage in bytes")
                    reg_db:set("skynet_service_memory_bytes", nil, 4096)
                    reg_db:define("worker_jobs_total", "counter", "Total jobs")
                    reg_db:inc("worker_jobs_total", nil, 3)

                    local reg_w1 = Metrics:new({ service = ".worker_1" })
                    reg_w1:define("skynet_service_memory_bytes", "gauge", "Lua VM memory usage in bytes")
                    reg_w1:set("skynet_service_memory_bytes", nil, 8192)
                    reg_w1:define("worker_jobs_total", "counter", "Total jobs")
                    reg_w1:inc("worker_jobs_total", nil, 5)

                    -- 模拟：.database/.worker_1 成功，.worker_2 返回错误，.coordinator_1 断开，.transport_1 超时未返回。
                    -- .entry（address=15）作为调用方应被跳过。
                    local responses = {
                        { base_error.succ,     reg_db:export() },
                        { base_error.succ,     reg_w1:export() },
                        { base_error.call_fail },
                        false,
                    }
                    return function()
                        index = index + 1
                        if index <= #responses then
                            return requests[index], responses[index]
                        end
                    end
                end,
            }
        end

        dispatch(1, 15, "metrics")
        assert.are.equal(150, used_timeout)
        assert.are.equal(5, #requests)
        for _, req in ipairs(requests) do
            assert.are_not.equal(15, req[1])
            assert.are.equal("metrics", req[3])
        end

        assert.are.equal(base_error.succ, result[1])
        local families = result[2]
        local by_name = {}
        for _, family in ipairs(families) do
            by_name[family.name] = family
        end

        local up_by_service = {}
        for _, sample in ipairs(by_name.skynet_service_up.samples) do
            up_by_service[sample.labels.service] = sample.value
        end
        assert.same({
            [".database"] = 1,
            [".worker_1"] = 1,
            [".worker_2"] = 0,
            [".coordinator_1"] = 0,
            [".transport_1"] = 0,
        }, up_by_service)
        assert.is_nil(up_by_service[".entry"])

        -- 合并后包含 .main 自身指标且渲染出的 Prometheus 文本不重复输出 HELP/TYPE。
        local mem_by_service = {}
        for _, sample in ipairs(by_name.skynet_service_memory_bytes.samples) do
            mem_by_service[sample.labels.service] = sample.value
        end
        assert.are.equal(4096, mem_by_service[".database"])
        assert.are.equal(8192, mem_by_service[".worker_1"])
        assert.is_true(mem_by_service[".main"] > 0)
        assert.are.equal("gauge", by_name.skynet_node_jemalloc_bytes.type)
        assert.same({ { labels = {}, value = 65536 } }, by_name.skynet_node_jemalloc_bytes.samples)

        local text = Metrics.render(families)
        local _, type_count = text:gsub("# TYPE skynet_service_memory_bytes gauge", "")
        assert.are.equal(1, type_count)
        local _, jobs_type_count = text:gsub("# TYPE worker_jobs_total counter", "")
        assert.are.equal(1, jobs_type_count)

        -- 模拟 NOUSE_JEMALLOC（memory.total() 返回 0）时独立上报 skynet_node_rss_bytes，不上报 skynet_node_jemalloc_bytes。
        package.loaded["skynet.memory"] = {
            total = function()
                return 0
            end,
        }
        files["/proc/self/status"] = "Name:\tskynet\nVmRSS:\t   12345 kB\n"
        requests = {}
        dispatch(1, 15, "metrics")
        assert.are.equal(base_error.succ, result[1])
        local rss_val, jemalloc_val
        for _, family in ipairs(result[2]) do
            if family.name == "skynet_node_rss_bytes" then
                rss_val = family.samples[1].value
            elseif family.name == "skynet_node_jemalloc_bytes" then
                jemalloc_val = family.samples[1].value
            end
        end
        assert.are.equal(12345 * 1024, rss_val)
        assert.is_nil(jemalloc_val)

        -- 支持自定义 timeout_ticks 并校验非法超时参数。
        requests = {}
        dispatch(1, 15, "metrics", { timeout_ticks = 80 })
        assert.are.equal(80, used_timeout)
        dispatch(1, 15, "metrics", { timeout_ticks = 0 })
        assert.same(table.pack(base_error.call_fail), result)
    end)

    it("metrics 命令隔离单个异常或类型冲突服务的导出，记日志标为 down 并继续返回健康服务指标", function()
        local Metrics = require("helper.metrics")
        start()
        local logs_before = #logs

        local requests = {}
        package.loaded["skynet"].request = function()
            return {
                add = function(_, request)
                    requests[#requests + 1] = request
                end,
                select = function()
                    local index = 0
                    local reg_db = Metrics:new({ service = ".database" })
                    reg_db:define("biz_events_total", "counter", "Business events")
                    reg_db:inc("biz_events_total", nil, 7)
                    local db_hist = Metrics.new_histogram({ 0.01, 0.1 })
                    Metrics.observe(db_hist, 0.005)
                    reg_db:set_histogram("biz_latency_seconds", { op = "save" }, db_hist, "Biz latency")

                    local reg_coord = Metrics:new({ service = ".coordinator_1" })
                    reg_coord:define("biz_events_total", "counter", "Business events")
                    reg_coord:inc("biz_events_total", nil, 2)

                    local bad_hist = Metrics.new_histogram({ 0.01, 0.5 })
                    Metrics.observe(bad_hist, 0.2)
                    local reg_bad_hist = Metrics:new({ service = ".transport_1" })
                    reg_bad_hist:set_histogram("biz_latency_seconds", { op = "save" }, bad_hist, "Biz latency")

                    -- .database 健康，.worker_1 畸形指标名，.worker_2 同名指标类型冲突，.coordinator_1 健康，.transport_1 histogram 桶不一致
                    local responses = {
                        { base_error.succ, reg_db:export() },
                        { base_error.succ, { { name = "1bad-metric", type = "gauge", samples = {} } } },
                        {
                            base_error.succ,
                            {
                                {
                                    name = "biz_events_total",
                                    type = "gauge",
                                    samples = { { labels = { service = ".worker_2" }, value = 99 } },
                                },
                            },
                        },
                        { base_error.succ, reg_coord:export() },
                        { base_error.succ, reg_bad_hist:export() },
                    }
                    return function()
                        index = index + 1
                        if index <= #responses then
                            return requests[index], responses[index]
                        end
                    end
                end,
            }
        end

        dispatch(1, 15, "metrics")
        assert.are.equal(base_error.succ, result[1])

        local families = result[2]
        local by_name = {}
        for _, family in ipairs(families) do
            by_name[family.name] = family
        end

        local up_by_service = {}
        for _, sample in ipairs(by_name.skynet_service_up.samples) do
            up_by_service[sample.labels.service] = sample.value
        end
        assert.same({
            [".database"] = 1,
            [".worker_1"] = 0,
            [".worker_2"] = 0,
            [".coordinator_1"] = 1,
            [".transport_1"] = 0,
        }, up_by_service)

        assert.are.equal("counter", by_name.biz_events_total.type)
        assert.same({
            { labels = { service = ".coordinator_1" }, value = 2 },
            { labels = { service = ".database" },      value = 7 },
        }, by_name.biz_events_total.samples)

        local rendered = Metrics.render(families)
        assert.matches('biz_events_total{service="%.database"} 7', rendered)
        assert.matches('biz_events_total{service="%.coordinator_1"} 2', rendered)

        local failure_logs = {}
        for i = logs_before + 1, #logs do
            failure_logs[#failure_logs + 1] = logs[i]
        end
        assert.are.equal(3, #failure_logs)
        assert.matches("%[main%] metrics 失败 error=.*service=%.worker_1", failure_logs[1])
        assert.matches("%[main%] metrics 失败 error=.*service=%.worker_2", failure_logs[2])
        assert.matches("%[main%] metrics 失败 error=.*service=%.transport_1", failure_logs[3])
    end)

    it("set_log_level 命令切换 .main 并广播全节点，汇总成功与失败数量", function()
        start()
        local log = require("log")
        local requests = {}
        package.loaded["skynet"].request = function()
            return {
                add = function(_, request)
                    requests[#requests + 1] = request
                end,
                select = function(_, timeout)
                    assert.are.equal(150, timeout)
                    local index = 0
                    -- 6 个子服务中 4 个成功，1 个失败，1 个超时未响应。
                    local responses = {
                        { base_error.succ,     { ok = true, level = "debug" } },
                        { base_error.succ,     { ok = true, level = "debug" } },
                        { base_error.call_fail },
                        { base_error.succ,     { ok = true, level = "debug" } },
                        { base_error.succ,     { ok = true, level = "debug" } },
                    }
                    return function()
                        index = index + 1
                        if index <= #responses then
                            return requests[index], responses[index]
                        end
                    end
                end,
            }
        end

        dispatch(1, 9, "set_log_level", "debug")
        assert.are.equal("debug", log.get_level())
        assert.are.equal(6, #requests)
        for _, req in ipairs(requests) do
            assert.are.equal("set_log_level", req[3])
            assert.are.equal("debug", req[4])
        end
        assert.same(table.pack(base_error.succ, { level = "debug", updated = 5, failed = 2 }), result)

        -- 非法级别在广播前快速失败，不发任何请求。
        requests = {}
        dispatch(1, 9, "set_log_level", "bogus")
        assert.same(table.pack(base_error.call_fail), result)
        assert.are.equal(0, #requests)
        assert.are.equal("debug", log.get_level())
    end)

    it("list_services 在 closing/failed 状态下仍可调用，便于卡关服时控制台解析服务名", function()
        start()
        instance._runtime.state = "closing"
        dispatch(1, 9, "list_services")
        assert.are.equal(base_error.succ, result[1])
        assert.are.equal(".main", result[2]["1"])

        instance._runtime.state = "failed"
        dispatch(1, 9, "list_services")
        assert.are.equal(base_error.succ, result[1])
        assert.are.equal(".main", result[2]["1"])
    end)
end)
