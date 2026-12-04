local class = require("class")
local skynet = require("skynet")

local Worker = class()
Worker.commands = { work = "work", ping = "ping" }

function Worker:ctor()
    self.mode = "normal"
    self.observer = nil
    self.prepared = false
    self.pings_during_prepare = 0
end

function Worker:init(params)
    self.mode = params.mode or require("fixtures.shutdown.test_runtime").shutdown_mode
    self.observer = params.observer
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
    skynet.sleep(5)
    return "work_done"
end

function Worker:ping()
    if self.mode == "prepare_slow" then
        self.pings_during_prepare = self.pings_during_prepare + 1
    end
    return "pong"
end

function Worker:prepare_close()
    if self.mode == "prepare_fail" then
        error("SHUTDOWN_FIXTURE_PREPARE_FAILED")
    end
    if self.mode == "prepare_slow" then
        if self.observer then
            skynet.send(self.observer, "lua", "prepare_started")
        end
        skynet.sleep(30)
        assert(self.pings_during_prepare > 0, "prepare_close 期间必须继续处理业务命令")
    end
    self.prepared = true
    return true
end

function Worker:close()
    if self.mode == "failure" then
        error("SHUTDOWN_FIXTURE_CLOSE_FAILED")
    end
    if self.mode == "slow_close" then
        skynet.sleep(350)
    end
    if self.mode == "closing_wait" then
        io.stderr:write("SHUTDOWN_FIXTURE_CLOSE_WAITING\n")
        io.stderr:flush()
        while true do skynet.sleep(1000) end
    end
    skynet.error("SHUTDOWN_FIXTURE_CLOSED " .. self.mode)
end

return Worker
