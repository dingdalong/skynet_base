local skynet = require("skynet.manager")
local rpc = require("rpc")
local error_code = require("error_code")

local runtime = require("fixtures.shutdown.test_runtime")
local mode = runtime.shutdown_mode
local port = runtime.shutdown_port
package.loaded["etc.cfg"] = {
    channel = "test",
    runtime = { control_port = port },
}
local node = require("node")
skynet.init(function()
    -- 仅供测试防挂死，不参与生产生命周期。
    skynet.timeout(1500, function() os.exit(99) end)
end)

if mode == "startup_slow" or mode == "startup_wait" then
    dofile("tests/fixtures/shutdown/main.lua")
else
    local work_started, work_completed = false, false
    local prepare_started, ping_during_prepare = false, false
    local dispatch = skynet.dispatch
    skynet.dispatch = function(protocol, callback)
        skynet.dispatch = dispatch
        dispatch(protocol, function(session, source, command, ...)
            if command == "work_started" then
                work_started = true
                return
            end
            if command == "prepare_started" then
                prepare_started = true
                return
            end
            callback(session, source, command, ...)
        end)
    end
    node.init(function(instance)
        local modes = mode == "in_flight" and { "normal" } or { "normal", mode }
        for index, value in ipairs(modes) do
            instance:launch("shutdown_worker", 1, { mode = value, observer = skynet.self() },
                string.format(".shutdown_worker_%d", index))
        end
        if mode == "in_flight" then
            local worker = skynet.localname(".shutdown_worker_1")
            skynet.fork(function()
                local code, result = rpc.call(worker, "work")
                assert(code == error_code.succ and result == "work_done")
                work_completed = true
            end)
            while not work_started do
                skynet.sleep(1)
            end
        elseif mode == "prepare_slow" then
            local worker = skynet.localname(".shutdown_worker_2")
            skynet.fork(function()
                while not prepare_started do
                    skynet.sleep(1)
                end
                local code, result = rpc.call(worker, "ping")
                assert(code == error_code.succ and result == "pong")
                ping_during_prepare = true
            end)
        end
        skynet.fork(function()
            if mode == "force_ready" or mode == "closing_wait" then
                io.stderr:write("SHUTDOWN_FIXTURE_READY\n")
                io.stderr:flush()
                return
            end
            local expected_ok = mode ~= "failure" and mode ~= "prepare_fail"
            assert(instance:close() == expected_ok)
            for _, service in ipairs(instance.services) do
                if service.name ~= "debug_console" then
                    local failed = mode == "failure" and service.name == ".shutdown_worker_2"
                    assert(service.closed == (not failed), service.name)
                end
            end
            if mode == "in_flight" then
                assert(work_completed, "关闭必须等待在途请求完成")
            elseif mode == "prepare_slow" then
                assert(ping_during_prepare, "prepare_close 期间必须继续处理业务命令")
            end
            io.stderr:write("SHUTDOWN_FIXTURE_FINISHED " .. mode .. "\n")
            io.stderr:flush()
            instance:shutdown({})
            instance:shutdown({})
        end)
    end)
end
