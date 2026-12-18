local class = require("class")
local skynet = require("skynet")
local rpc = require("rpc")
local base_error = require("base_error")

local Worker = class()
Worker.commands = { work = true, long_wait = true, ping = true }
Worker.closing_commands = { ping = true }

function Worker:ctor()
    self.mode = "normal"
    self.observer = nil
    self.pings_during_close = 0
    self.closed_resource = false
    self.control_dir = nil
    self.dependency = nil
    self.close_attempts = 0
    self.interrupting = false
    self.wait_co = nil
    self.begin_close_calls = 0
end

function Worker:init(params)
    self.mode = params.mode or require("fixtures.shutdown.test_runtime").shutdown_mode
    self.observer = params.observer
    self.control_dir = params.control_dir
    self.dependency = params.dependency
    if not params.secondary and (self.mode == "startup_slow" or self.mode == "startup_wait") then
        io.stderr:write("SHUTDOWN_FIXTURE_INIT_WAITING\n")
        io.stderr:flush()
        if self.mode == "startup_wait" then
            while true do skynet.sleep(1000) end
        end
        skynet.sleep(350)
        io.stderr:write("SHUTDOWN_FIXTURE_INIT_FINISHED\n")
        io.stderr:flush()
    end
end

function Worker:work()
    if self.observer then
        skynet.send(self.observer, "lua", "work_started")
    end
    skynet.sleep(10)
    assert(not self.closed_resource, "在途命令完成前绝不能提前释放底层资源")
    return "work_done"
end

function Worker:long_wait()
    if self.observer then
        skynet.send(self.observer, "lua", "long_wait_started")
    end
    if not self.interrupting then
        local co = coroutine.running()
        self.wait_co = co
        skynet.wait(co)
        self.wait_co = nil
    end
    assert(self.interrupting, "长命令必须由 begin_close 提前唤醒")
    assert(not self.closed_resource, "长命令退出前绝不能提前调用 close")
    return "interrupted"
end

function Worker:begin_close()
    self.begin_close_calls = self.begin_close_calls + 1
    self.interrupting = true
    local co = self.wait_co
    if co then
        self.wait_co = nil
        skynet.wakeup(co)
    end
end

function Worker:ping()
    if self.mode == "close_slow" then
        self.pings_during_close = self.pings_during_close + 1
    end
    return "pong"
end

function Worker:close()
    self.close_attempts = self.close_attempts + 1
    if self.mode == "failure" then
        io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_FAILED\n")
        io.stderr:flush()
        error("SHUTDOWN_FIXTURE_CLOSE_FAILED")
    end
    if self.mode == "failure_recover" then
        local marker = self.control_dir .. "/allow-recover"
        local f = io.open(marker, "rb")
        if not f then
            io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_FAILED attempt=" .. tostring(self.close_attempts) .. "\n")
            io.stderr:flush()
            return false
        end
        f:close()
        if self.dependency then
            local code, reply = rpc.call(self.dependency, "ping")
            assert(code == base_error.succ and reply == "pong", "重试关闭时底层依赖必须仍处于可用状态")
        end
        io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_RECOVERED attempt=" .. tostring(self.close_attempts) .. "\n")
        io.stderr:flush()
    end
    if self.mode == "close_slow" then
        if self.observer then
            skynet.send(self.observer, "lua", "close_started")
        end
        skynet.sleep(30)
        assert(self.pings_during_close > 0, "close 期间必须继续处理 closing_commands")
    end
    if self.mode == "slow_close" then
        skynet.sleep(350)
    end
    if self.mode == "file_slow_close" then
        io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_SLOW_START\n")
        io.stderr:flush()
        skynet.sleep(150)
    end
    if self.mode == "closing_wait" then
        io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_WAITING\n")
        io.stderr:flush()
        while true do skynet.sleep(1000) end
    end
    self.closed_resource = true
    skynet.error("SHUTDOWN_FIXTURE_CLOSED " .. self.mode)
    return true
end

return Worker
