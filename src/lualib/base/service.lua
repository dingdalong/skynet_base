local class = require("class")
local skynet = require("skynet")
local base_error = require("base_error")
local hotfix = require("hotfix")
local log = require("log")
local Metrics = require("helper.metrics")

local BUILTIN_COMMANDS = {
    status = true,
    init = true,
    close = true,
    metrics = true,
    set_log_level = true,
}

local SERVICE_CLOSE_GUARD_MT = {
    __close = function(guard)
        if not guard.finished then
            local svc = guard.service
            svc.drain_waiter = nil
            svc.state = "failed"
            guard.attempt.succeeded = false
            if svc.close_attempt == guard.attempt then
                svc.close_attempt = nil
            end
            for _, waiter in ipairs(guard.attempt.waiters) do
                skynet.wakeup(waiter)
            end
        end
    end,
}

local ACTIVE_COMMAND_GUARD_MT = {
    __close = function(guard)
        local svc = guard.service
        svc.active_commands = svc.active_commands - 1
        if svc.active_commands == 0 and svc.drain_waiter then
            local waiter = svc.drain_waiter
            svc.drain_waiter = nil
            skynet.wakeup(waiter)
        end
    end,
}

---@class base.CommandContext
---@field source integer
---@field session integer

---@class base.CommandMetric
---@field calls integer
---@field duration_seconds number

---@class base.CloseAttempt
---@field waiters thread[]
---@field succeeded boolean

---@class base.Service
---@field new fun(self: base.Service, instance: table): base.Service
---@field instance table
---@field name string
---@field state "created"|"initializing"|"ready"|"closing"|"closed"|"failed"
---@field owner integer?
---@field active_commands integer
---@field close_attempt base.CloseAttempt?
---@field drain_waiter thread?
---@field command_metrics table<string, base.CommandMetric>
---@field error_count integer
local Service = class()

---@return integer
---@return number
local function clock_start()
    if type(skynet.hpc) == "function" then
        return skynet.hpc(), 1e9
    end
    if type(skynet.now) == "function" then
        return skynet.now(), 100
    end
    return 0, 1
end

---@param started integer
---@param scale number
---@return number
local function clock_elapsed(started, scale)
    local now
    if scale == 1e9 and type(skynet.hpc) == "function" then
        now = skynet.hpc()
    elseif scale == 100 and type(skynet.now) == "function" then
        now = skynet.now()
    else
        return 0
    end
    local delta = now - started
    if delta <= 0 then
        return 0
    end
    return delta / scale
end

---@param params any
local function apply_initial_log_level(params)
    local configured
    if type(params) == "table" and (type(params.log_level) == "string" or type(params.log_level) == "number") then
        configured = params.log_level
    else
        local ok, cfg = pcall(require, "etc.cfg")
        if ok and type(cfg) == "table" and type(cfg.runtime) == "table" and cfg.runtime.log_level ~= nil then
            configured = cfg.runtime.log_level
        end
    end
    if configured ~= nil then
        log.set_level(configured)
    end
end

---@param instance table
function Service:ctor(instance)
    self.instance = instance
    self.name = SERVICE_NAME or "service"
    self.owner = nil
    self.state = "created"
    self.active_commands = 0
    self.close_attempt = nil
    self.drain_waiter = nil
    self.command_metrics = {}
    self.error_count = 0
end

---@param command any
---@return string
function Service:_metric_command_label(command)
    if type(command) == "string" then
        if BUILTIN_COMMANDS[command] or (self.instance.commands ~= nil and self.instance.commands[command] == true) then
            return command
        end
    end
    return "__unknown__"
end

---@param command any
---@param elapsed_seconds number
---@param failed boolean
function Service:_record_command(command, elapsed_seconds, failed)
    local label = self:_metric_command_label(command)
    local stat = self.command_metrics[label]
    if not stat then
        stat = { calls = 0, duration_seconds = 0 }
        self.command_metrics[label] = stat
    end
    stat.calls = stat.calls + 1
    stat.duration_seconds = stat.duration_seconds + elapsed_seconds
    if failed then
        self.error_count = self.error_count + 1
    end
end

---@param opts table|string|nil
---@return string
function Service:_resolve_service_label(opts)
    if type(opts) == "table" and type(opts.service) == "string" and opts.service ~= "" then
        return opts.service
    end
    if type(opts) == "string" and opts ~= "" then
        return opts
    end
    return self.name
end

---采集服务框架内建运行指标（不调用实例自定义 `metrics()` 钩子，避免嵌套重入）。
---@param opts table|string|nil
---@return helper.MetricFamily[]
function Service:collect_builtin_metrics(opts)
    local service_label = self:_resolve_service_label(opts)
    local reg = Metrics:new({ service = service_label })

    reg:define("skynet_service_commands_total", "counter", "Total number of service commands invoked")
    reg:define(
        "skynet_service_command_duration_seconds_sum",
        "counter",
        "Total time spent executing service commands in seconds"
    )
    reg:define("skynet_service_errors_total", "counter", "Total number of service command errors")
    reg:define("skynet_service_active_commands", "gauge", "Current number of in-flight service commands")
    reg:define("skynet_service_memory_bytes", "gauge", "Lua VM memory usage in bytes")

    for command_name, stat in pairs(self.command_metrics) do
        reg:inc("skynet_service_commands_total", { command = command_name }, stat.calls)
        reg:inc("skynet_service_command_duration_seconds_sum", { command = command_name }, stat.duration_seconds)
    end
    reg:inc("skynet_service_errors_total", nil, self.error_count)
    reg:set("skynet_service_active_commands", nil, self.active_commands)
    reg:set("skynet_service_memory_bytes", nil, collectgarbage("count") * 1024)

    if type(skynet.mqlen) == "function" then
        local ok, mqlen = pcall(skynet.mqlen)
        if ok and type(mqlen) == "number" then
            reg:define("skynet_service_mqlen", "gauge", "Pending Skynet message queue length")
            reg:set("skynet_service_mqlen", nil, mqlen)
        end
    end
    if type(skynet.task) == "function" then
        local ok, tasks = pcall(skynet.task)
        if ok and type(tasks) == "number" then
            reg:define("skynet_service_tasks", "gauge", "Current number of pending Skynet tasks")
            reg:set("skynet_service_tasks", nil, tasks)
        end
    end
    if type(skynet.stat) == "function" then
        local ok_cpu, cpu = pcall(skynet.stat, "cpu")
        if ok_cpu and type(cpu) == "number" and cpu == cpu and cpu ~= math.huge and cpu >= 0 then
            reg:define(
                "skynet_service_cpu_seconds_total",
                "counter",
                "Total CPU time consumed by the service in seconds"
            )
            reg:inc("skynet_service_cpu_seconds_total", nil, cpu)
        end
        local ok_msg, messages = pcall(skynet.stat, "message")
        if
            ok_msg
            and type(messages) == "number"
            and messages == messages
            and messages ~= math.huge
            and messages >= 0
        then
            reg:define(
                "skynet_service_messages_total",
                "counter",
                "Total number of messages processed by the service"
            )
            reg:inc("skynet_service_messages_total", nil, messages)
        end
    end

    return reg:export()
end

---合并框架内建指标与实例可选非让出 `metrics()` 钩子返回指标。
---@param opts table|string|nil
---@return helper.MetricFamily[]
function Service:_collect_metrics(opts)
    local service_label = self:_resolve_service_label(opts)
    local builtin = self:collect_builtin_metrics(service_label)
    if self.state == "ready" and type(self.instance.metrics) == "function" then
        local custom = self.instance:metrics(service_label)
        if type(custom) == "table" then
            return Metrics.merge({ builtin, custom })
        end
    end
    return builtin
end

---计数覆盖让出期间，经 Lua 5.5 `<close>` 守卫确保异常时同样释放占用且不抹除原始调用栈。
---@param method string
---@param ... any
---@return any ...
function Service:_invoke(method, ...)
    self.active_commands = self.active_commands + 1
    local _active_guard <close> = setmetatable({ service = self }, ACTIVE_COMMAND_GUARD_MT)
    local _ = _active_guard
    return self.instance[method](self.instance, ...)
end

---@param context base.CommandContext
---@param command string
---@param ... any
---@return base_error
---@return any ...
function Service:_execute(context, command, ...)
    local allowed = self.instance.commands ~= nil and self.instance.commands[command] == true
    if command == "status" then
        return base_error.succ,
            self.state == "ready" and self.instance.status and self.instance:status() or self.state
    end
    if command == "init" then
        if self.state ~= "created" then
            return base_error.invalid_command
        end
        self.owner = context.source
        self.state = "initializing"
        apply_initial_log_level(...)
        if self.instance.init then
            assert(self:_invoke("init", ...) ~= false, "服务初始化失败")
        end
        assert(self.state == "initializing", "服务初始化被关闭中断")
        self.state = "ready"
        log.info(SERVICE_NAME, "init", "服务就绪")
        return base_error.succ, true
    end
    if command == "close" then
        if context.source ~= self.owner then
            return base_error.invalid_command
        end
        if self.state == "closed" then
            return base_error.succ, true
        end
        if self.state == "closing" then
            local attempt = assert(self.close_attempt)
            local co = coroutine.running()
            attempt.waiters[#attempt.waiters + 1] = co
            skynet.wait(co)
            return attempt.succeeded and base_error.succ or base_error.call_fail, attempt.succeeded
        end
        self.state = "closing"
        local attempt = { waiters = {}, succeeded = false }
        self.close_attempt = attempt
        local close_guard <close> = setmetatable({
            service = self,
            attempt = attempt,
            finished = false,
        }, SERVICE_CLOSE_GUARD_MT)
        local _ = close_guard
        -- 先拒绝新业务命令并等待所有已受理的在途命令执行完毕，再调用 instance:close() 释放底层资源
        -- （避免数据库/Redis 等服务在在途读写完成前提前断开连接）。
        while self.active_commands > 0 do
            local co = coroutine.running()
            self.drain_waiter = co
            skynet.wait(co)
        end
        self.drain_waiter = nil
        local ok, result = true, true
        if self.instance.close then
            ok, result = xpcall(self.instance.close, debug.traceback, self.instance)
        end
        -- 若 instance:close() 期间有显式放行的 closing_commands 在途，收尾再等其归零。
        while self.active_commands > 0 do
            local co = coroutine.running()
            self.drain_waiter = co
            skynet.wait(co)
        end
        self.drain_waiter = nil
        local succeeded = ok and result ~= false
        attempt.succeeded = succeeded
        self.close_attempt = nil
        self.state = succeeded and "closed" or "failed"
        close_guard.finished = true
        for _, waiter in ipairs(attempt.waiters) do
            skynet.wakeup(waiter)
        end
        if not succeeded then
            log.failure(SERVICE_NAME, "close", ok and "清理返回失败" or result)
        end
        return succeeded and base_error.succ or base_error.call_fail, succeeded
    end
    if command == "set_log_level" and not allowed then
        local level = ...
        log.set_level(level)
        return base_error.succ, { ok = true, level = log.get_level() }
    end
    if command == "metrics" and not allowed then
        local opts = ...
        return base_error.succ, self:_collect_metrics(opts)
    end
    local cleanup = (self.state == "closing" or self.state == "closed" or self.state == "failed")
        and self.instance.closing_commands
        and self.instance.closing_commands[command]
    if not allowed or (self.state ~= "ready" and not cleanup) then
        log.info(SERVICE_NAME, "dispatch", "拒绝命令 command=%s state=%s", tostring(command), self.state)
        return base_error.invalid_command
    end
    return base_error.succ, self:_invoke(command, context, ...)
end

local INVOKE_METRIC_GUARD_MT = {
    __close = function(guard)
        if not guard.recorded then
            guard.recorded = true
            guard.service:_record_command(
                guard.command,
                clock_elapsed(guard.started, guard.scale),
                true
            )
        end
    end,
}

---@param self base.Service
---@param metric_guard { command: any, started: integer, scale: number, recorded: boolean }
---@param code base_error
---@param ... any
---@return base_error
---@return any ...
local function finish_invoke(self, metric_guard, code, ...)
    metric_guard.recorded = true
    self:_record_command(
        metric_guard.command,
        clock_elapsed(metric_guard.started, metric_guard.scale),
        code == base_error.call_fail
    )
    return code, ...
end

---@param context base.CommandContext
---@param command string
---@param ... any
---@return base_error
---@return any ...
function Service:invoke(context, command, ...)
    local started, scale = clock_start()
    local metric_guard <close> = setmetatable({
        service = self,
        command = command,
        started = started,
        scale = scale,
        recorded = false,
    }, INVOKE_METRIC_GUARD_MT)
    return finish_invoke(self, metric_guard, self:_execute(context, command, ...))
end

---@param self base.Service
---@param session integer
---@param command any
---@param ok boolean
---@param ... any
local function finish_dispatch(self, session, command, ok, ...)
    if not ok then
        local err = ...
        if command == "init" and self.state == "initializing" then
            self.state = "failed"
        end
        log.failure(SERVICE_NAME, tostring(command), err)
        if session ~= 0 then
            skynet.retpack(base_error.call_fail)
        end
        return
    end
    if session ~= 0 then
        skynet.retpack(...)
    end
end

---@param session integer
---@param source integer
---@param command string
---@param ... any
function Service:dispatch(session, source, command, ...)
    finish_dispatch(
        self,
        session,
        command,
        xpcall(self.invoke, debug.traceback, self, { source = source, session = session }, command, ...)
    )
end

---@param module_name string
function Service.start(module_name)
    skynet.start(function()
        local service_class = require(module_name)
        local runtime = require("service"):new(service_class:new())
        hotfix.install_debug_command()
        skynet.dispatch("lua", function(...)
            runtime:dispatch(...)
        end)
    end)
end

return Service
