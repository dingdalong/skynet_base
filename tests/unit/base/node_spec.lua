local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("node", function()
    local scope, instance, runtime, start, dispatch, environment, result, start_services
    local launched, calls, named, failure, now, forks, exits, logs, debug_installed, watcher
    before_each(function()
        instance, runtime, start, dispatch, result = nil, nil, nil, nil, nil
        launched, calls, named, forks, exits, logs = {}, {}, {}, {}, {}, {}
        failure, now, debug_installed = nil, 0, false
        watcher = {
            started = false,
            closed = false,
            start = function(self, request_only)
                self.started = true
                self.request_only = request_only
            end,
            apply = function(self, paths)
                self.requested = paths
                return "ok", "已生效 files=" .. table.concat(paths, ",")
            end,
            close = function(self)
                assert.are.equal(6, #calls)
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
            now = function() return now end,
            newservice = function(name, ...)
                assert.is_true(debug_installed)
                assert.is_function(dispatch)
                assert.is_true(runtime.state == "initializing" or runtime.state == "ready" and instance.changing_app)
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
                    assert.are.equal(6, #calls)
                    return watcher
                end
            },
            ["skynet.manager"] = skynet,
            skynet = skynet,
            ["rpc"] = {
                call_no_timeout = function(address, command, params)
                    calls[#calls + 1] = { address, command, params }
                    if command == "init" and address == failure then return error_code.call_fail end
                    return error_code.succ, true
                end
            },
            ["etc.cfg"] = {
                channel = "test",
                runtime = { control_port = 18001 },
            },
        })
        -- 节点与服务运行时使用同一 loader 上下文，避免修改测试全局环境。
        environment = setmetatable({
            SERVICE_NAME = "main",
            os = { exit = function(code) exits[#exits + 1] = code end },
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

    it("公共初始化先于业务回调，业务服务完成后节点就绪", function()
        start()
        assert.same({ { "debug_console", "127.0.0.1", 18001 }, { "database" }, { "worker" }, { "worker" },
            { "coordinator" }, { "transport" }, { "entry" } }, launched)
        assert.same({ workers = { 12, 13 } }, calls[4][3])
        assert.same({ coordinators = { 14 }, transports = { 15 } }, calls[6][3])
        assert.are.equal(1, named[".main"])
        assert.are.equal(11, named[".database"])
        assert.are.equal(12, named[".worker_1"])
        assert.are.equal(16, named[".entry"])
        assert.are.equal("ready", runtime.state)
        assert.are.equal(1, runtime.owner)
        assert.are.equal(0, runtime.active_commands)
        assert.are.equal(require("node").Node, getmetatable(instance))
        assert.are.equal("[main] init 服务就绪", logs[#logs])
        assert.is_true(instance:close())
        assert.is_true(instance:close())
        local prepared, closed = {}, {}
        for _, call in ipairs(calls) do
            if call[2] == "prepare_close" then prepared[#prepared + 1] = call[1] end
            if call[2] == "close" then closed[#closed + 1] = call[1] end
        end
        assert.same({ 16, 15, 14, 13, 12, 11 }, prepared)
        assert.same({ 16, 15, 14, 13, 12, 11 }, closed)
        -- 全部 prepare_close 必须先于第一个 close 完成。
        local last_prepare, first_close
        for index, call in ipairs(calls) do
            if call[2] == "prepare_close" then last_prepare = index end
            if call[2] == "close" and not first_close then first_close = index end
        end
        assert.is_true(last_prepare < first_close)
        for _, service in ipairs(instance.services) do
            if service.name ~= "debug_console" then assert.is_true(service.closed) end
        end
        assert.same({}, exits)
        assert.is_false(watcher.started)
    end)
    it("开发渠道在全部服务就绪后监听，关闭前先停止监听", function()
        package.loaded["etc.cfg"].channel = "develop"
        start()
        assert.is_true(watcher.started)
        assert.is_false(watcher.request_only)
        for index = 2, #instance.services do assert.is_true(instance.services[index].ready) end
        assert.is_true(instance:close())
        assert.is_true(watcher.closed)
    end)
    it("不同节点回调复用相同公共初始化且只执行一次", function()
        local previous
        for _, name in ipairs({ "search", "storage" }) do
            launched, calls, named = {}, {}, {}
            local runs = 0
            local callback = function(node_instance)
                runs = runs + 1
                assert.are.equal("initializing", runtime.state)
                assert.same({ { "debug_console", "127.0.0.1", 18001 } }, launched)
                node_instance:launch(name, 1)
            end
            require("node").init(callback)
            start()
            assert.are.equal("ready", runtime.state)
            assert.are.equal(1, named[".main"])
            assert.are.equal(11, named["." .. name .. "_1"])
            assert.are.equal(1, runs)
            assert.are.equal(error_code.invalid_command, runtime:invoke({ source = 1 }, "init", callback))
            assert.are.equal(1, runs)
            assert.is_true(instance ~= previous)
            previous = instance
        end
    end)
    it("启动回调异常仍回收其已创建服务并退出失败码", function()
        start_services = function(node_instance)
            node_instance:launch("worker", 1)
            error("startup callback failed", 0)
        end
        start()
        assert.matches("^%[main%] init 失败 error=.*startup callback failed", logs[1])
        assert.is_true(instance.services[2].closed)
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
        assert.are.equal(11, named[".worker_1"])
        assert.are.equal(12, named[".worker"])
        assert.same({ 12, "init", { enabled = true } }, calls[2])
        assert.are.equal("ready", runtime.state)
    end)
    it("节点业务启动回调必须可调用", function()
        local ok, err = pcall(function() require("node").init({}) end)
        assert.is_false(ok)
        assert.matches("节点启动回调必须是 function", err)
    end)
    it("部分初始化失败记录错误并回收已创建服务后退出", function()
        package.loaded["etc.cfg"].channel = "develop"
        failure = 14
        start()
        assert.is_false(watcher.started)
        assert.matches("^%[main%] init 失败 error=.*初始化服务失败: %.coordinator_1", logs[1])
        assert.is_true(instance.services[5].closed)
        assert.are.equal(5, #launched)
        local prepared, closed = {}, {}
        for _, call in ipairs(calls) do
            if call[2] == "prepare_close" then prepared[#prepared + 1] = call[1] end
            if call[2] == "close" then closed[#closed + 1] = call[1] end
        end
        -- 14 初始化失败尚未 ready，只对已就绪服务执行 prepare_close，但全部已启动服务都要 close。
        assert.same({ 13, 12, 11 }, prepared)
        assert.same({ 14, 13, 12, 11 }, closed)
        assert.same({ 1 }, exits)
    end)
    it("启动清理失败继续回收其余服务并退出失败码", function()
        failure = 14
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "close" and address == 14 then return error_code.call_fail end
            return original_call(address, command, ...)
        end
        start()
        assert.is_false(instance.close_succeeded)
        assert.is_true(instance.services[2].closed)
        assert.is_false(instance.services[5].closed)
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
        assert.are.equal(72000, now)
        assert.are.equal(18, #calls)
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
                    local responses = { { error_code.succ, "ready" }, { error_code.call_fail }, false }
                    return function()
                        index = index + 1
                        if index <= 3 then return requests[index], responses[index] end
                    end
                end,
            }
        end
        dispatch(1, 9, "status")
        assert.same({ { 11, "lua", "status", n = 3 }, { 12, "lua", "status", n = 3 }, { 13, "lua", "status", n = 3 },
            { 14, "lua", "status", n = 3 }, { 15, "lua", "status", n = 3 },
            { 16, "lua", "status", n = 3 } }, requests)
        assert.same(table.pack(error_code.succ, table.concat({
            ".database 11 ready", ".worker_1 12 failed", ".worker_2 13 failed", ".coordinator_1 14 unavailable",
            ".transport_1 15 unavailable", ".entry 16 unavailable",
        }, "\n")), result)
    end)
    it("prepare_close 异常继续准备和清理其余服务并报告失败", function()
        start()
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if command == "prepare_close" and address == 15 then return error_code.call_fail, false end
            return original_call(address, command, ...)
        end
        assert.is_false(instance:close())
        assert.is_true(instance.services[7].closed)
        assert.is_true(instance.services[2].closed)
    end)
    it("关闭异常继续清理其余服务并报告失败", function()
        start()
        local original_call = package.loaded["rpc"].call_no_timeout
        package.loaded["rpc"].call_no_timeout = function(address, command, ...)
            if address == 16 then return error_code.call_fail end
            return original_call(address, command, ...)
        end
        assert.is_false(instance:close())
        assert.is_false(instance.services[7].closed)
        assert.is_true(instance.services[2].closed)
    end)
    it("关服在 fork 前防重入并按清理结果退出", function()
        start()
        dispatch(1, 9, "shutdown")
        assert.same(table.pack(error_code.succ, true), result)
        dispatch(1, 9, "shutdown")
        assert.is_true(instance.closing)
        assert.are.equal(1, #forks)
        forks[1]()
        assert.same({ 0 }, exits)
    end)
    it("强制关闭在 fork 前防重入并跳过清理", function()
        start()
        dispatch(1, 9, "force_shutdown")
        assert.same(table.pack(error_code.succ, true), result)
        dispatch(1, 9, "force_shutdown")
        dispatch(1, 9, "shutdown")
        assert.is_true(instance.closing)
        assert.is_false(instance.close_started)
        assert.are.equal(1, #forks)
        forks[1]()
        assert.same({ 1 }, exits)
        assert.are.equal(6, #calls)
    end)
    it("启动等待期间报告初始化状态且仅允许显式强制退出", function()
        package.loaded["etc.cfg"].channel = "develop"
        package.loaded["rpc"].call_no_timeout = function() coroutine.yield() end
        local starting = coroutine.create(start)
        assert.is_true(coroutine.resume(starting))
        assert.is_false(watcher.started)
        assert.are.equal("debug_console", launched[1][1])
        dispatch(1, 9, "status")
        assert.same(table.pack(error_code.succ, "initializing"), result)
        dispatch(1, 9, "shutdown")
        assert.same(table.pack(error_code.invalid_command), result)
        dispatch(1, 9, "force_shutdown")
        assert.same(table.pack(error_code.succ, true), result)
        forks[1]()
        assert.same({ 1 }, exits)
    end)
    it("关服等待期间显式强制退出", function()
        start()
        package.loaded["rpc"].call_no_timeout = function() coroutine.yield() end
        instance:shutdown({})
        local closing = coroutine.create(forks[1])
        assert.is_true(coroutine.resume(closing))
        assert.is_true(instance.close_started)
        assert.is_false(instance.close_done)
        dispatch(1, 9, "force_shutdown")
        dispatch(1, 9, "force_shutdown")
        assert.are.equal(2, #forks)
        forks[2]()
        assert.same({ 1 }, exits)
    end)
    it("清理完成后的退出让出期间接受强制关闭也退出失败码", function()
        start()
        instance:shutdown({})
        local closing = coroutine.create(forks[1])
        assert.is_true(coroutine.resume(closing))
        assert.is_true(instance.close_done)
        instance:force_shutdown({})
        assert.is_true(coroutine.resume(closing))
        assert.same({ 1 }, exits)
    end)
    it("并发 close 等待同一次关闭结果", function()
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
        assert.is_true(coroutine.resume(b))
        assert.is_true(first)
        assert.is_true(second)
    end)

    describe("容器控制文件", function()
        local files

        before_each(function()
            package.loaded["etc.cfg"].runtime.file_control = true
            files = { ["/tmp/skynet-hotfix"] = "stale\nsrc/old.lua\n", ["/tmp/skynet-stop"] = "" }
            environment.os.remove = function(path)
                local existed = files[path] ~= nil
                files[path] = nil
                return existed or nil
            end
            environment.os.rename = function(from, to)
                files[to] = assert(files[from])
                files[from] = nil
                return true
            end
            environment.io = {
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
            }
        end)

        it("启动清除上次留下的控制文件，非开发渠道只记录源码基线", function()
            start()
            assert.are.equal("", files["/tmp/skynet-ready"])
            assert.is_nil(files["/tmp/skynet-hotfix"])
            assert.is_nil(files["/tmp/skynet-stop"])
            assert.is_true(watcher.started)
            assert.is_true(watcher.request_only)
            assert.are.equal(6, #launched)
        end)

        it("开发渠道的容器节点同时定时扫描源码", function()
            package.loaded["etc.cfg"].channel = "develop"
            start()
            assert.is_false(watcher.request_only)
        end)

        it("按请求文件热修并回显请求编号，收到关服文件后结束轮询", function()
            start()
            files["/tmp/skynet-hotfix"] = "token-1\nsrc/service/a.lua\n../server_template/src/lualib/b.lua\n"
            local loop = coroutine.create(forks[1])
            assert.is_true(coroutine.resume(loop))
            assert.same({ "src/service/a.lua", "../server_template/src/lualib/b.lua" }, watcher.requested)
            assert.is_nil(files["/tmp/skynet-hotfix"])
            assert.is_nil(files["/tmp/skynet-hotfix-result.tmp"])
            assert.are.equal("token-1\nok\n已生效 files=src/service/a.lua,../server_template/src/lualib/b.lua\n",
                files["/tmp/skynet-hotfix-result"])
            files["/tmp/skynet-stop"] = ""
            assert.is_true(coroutine.resume(loop))
            assert.are.equal("dead", coroutine.status(loop))
            assert.is_true(instance.shutdown_started)
        end)

        it("缺少文件列表的请求直接返回失败，不触发热修", function()
            start()
            files["/tmp/skynet-hotfix"] = "token-2\n"
            assert.is_true(coroutine.resume(coroutine.create(forks[1])))
            assert.is_nil(watcher.requested)
            assert.are.equal("token-2\nrejected\n热修请求缺少请求编号或文件列表\n", files["/tmp/skynet-hotfix-result"])
        end)

        it("写回结果失败只记录日志，轮询继续处理关服", function()
            start()
            files["/tmp/skynet-hotfix"] = "token-3\nsrc/service/a.lua\n"
            environment.os.rename = function() return nil, "磁盘已满" end
            local loop = coroutine.create(forks[1])
            assert.is_true(coroutine.resume(loop))
            assert.matches("%[main%] answer_hotfix_request 失败 error=.*磁盘已满", logs[#logs])
            files["/tmp/skynet-stop"] = ""
            assert.is_true(coroutine.resume(loop))
            assert.is_true(instance.shutdown_started)
        end)
    end)
end)
