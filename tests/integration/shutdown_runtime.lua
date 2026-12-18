local skynet = require("skynet.manager")
local rpc = require("rpc")
local base_error = require("base_error")

local runtime = require("fixtures.shutdown.test_runtime")
local mode = runtime.shutdown_mode
local port = runtime.shutdown_port
package.loaded["etc.cfg"] = {
    runtime = {
        control_dir = runtime.shutdown_control_dir,
        debug_console_port = port,
    },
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
    local long_wait_started, long_wait_interrupted = false, false
    local close_started, ping_during_close = false, false
    local dispatch = skynet.dispatch
    skynet.dispatch = function(protocol, callback)
        skynet.dispatch = dispatch
        dispatch(protocol, function(session, source, command, ...)
            if command == "work_started" then
                work_started = true
                return
            end
            if command == "long_wait_started" then
                long_wait_started = true
                return
            end
            if command == "close_started" then
                close_started = true
                return
            end
            callback(session, source, command, ...)
        end)
    end
    node.init(function(instance)
        local single = mode == "in_flight" or mode == "begin_close_interrupt"
        local modes = single and { "normal" } or { "normal", mode }
        for index, value in ipairs(modes) do
            instance:launch("shutdown_worker", 1, {
                mode = value,
                observer = skynet.self(),
                control_dir = runtime.shutdown_control_dir,
                dependency = index == 2 and ".shutdown_worker_1" or nil,
            }, string.format(".shutdown_worker_%d", index))
        end
        if mode == "in_flight" then
            local worker = skynet.localname(".shutdown_worker_1")
            skynet.fork(function()
                local code, result = rpc.call(worker, "work")
                assert(code == base_error.succ and result == "work_done")
                work_completed = true
            end)
            while not work_started do
                skynet.sleep(1)
            end
        elseif mode == "begin_close_interrupt" then
            local worker = skynet.localname(".shutdown_worker_1")
            skynet.fork(function()
                local code, result = rpc.call_no_timeout(worker, "long_wait")
                assert(code == base_error.succ and result == "interrupted")
                long_wait_interrupted = true
            end)
            while not long_wait_started do
                skynet.sleep(1)
            end
        elseif mode == "close_slow" then
            local worker = skynet.localname(".shutdown_worker_2")
            skynet.fork(function()
                while not close_started do
                    skynet.sleep(1)
                end
                local code, result = rpc.call(worker, "ping")
                assert(code == base_error.succ and result == "pong")
                ping_during_close = true
            end)
        end
        skynet.fork(function()
            if
                mode == "file_stop"
                or mode == "file_slow_close"
                or mode == "closing_wait"
                or mode == "failure"
                or mode == "failure_recover"
            then
                io.stderr:write("SHUTDOWN_FIXTURE_READY\n")
                io.stderr:flush()
                return
            end
            assert(instance:close() == true)
            for _, service in ipairs(instance.services) do
                assert(service.closed == true, service.name)
            end
            if mode == "in_flight" then
                assert(work_completed, "关闭必须等待在途请求完成")
            elseif mode == "begin_close_interrupt" then
                assert(long_wait_interrupted, "begin_close 必须打断长时间运行命令后正常关服")
            elseif mode == "close_slow" then
                assert(ping_during_close, "close 期间必须继续处理 closing_commands")
            end
            io.stderr:write("SHUTDOWN_FIXTURE_FINISHED " .. mode .. "\n")
            io.stderr:flush()
            instance:shutdown({})
            instance:shutdown({})
        end)
    end)
end
