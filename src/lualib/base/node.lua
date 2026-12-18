local class = require("class")
local skynet = require("skynet.manager")
local Service = require("service")
local hotfix = require("hotfix")
local rpc = require("rpc")
local log = require("log")
local base_error = require("base_error")
local HotfixWatch = require("helper.hotfix_watch")
local Metrics = require("helper.metrics")

local DEFAULT_METRICS_TIMEOUT_TICKS = 150
local DEFAULT_LOG_LEVEL_TIMEOUT_TICKS = 150

---@return number?
local function read_process_rss_bytes()
    local file = io.open("/proc/self/status", "rb")
    if not file then
        return nil
    end
    local ok, content = pcall(file.read, file, "a")
    file:close()
    if not ok or type(content) ~= "string" then
        return nil
    end
    local kb = content:match("VmRSS:%s*(%d+)%s*kB")
    local num = kb and tonumber(kb) or nil
    if num and num >= 0 then
        return num * 1024
    end
    return nil
end

---@return number?
local function read_jemalloc_bytes()
    local ok_mem_mod, skynet_memory = pcall(require, "skynet.memory")
    if ok_mem_mod and type(skynet_memory) == "table" and type(skynet_memory.total) == "function" then
        local ok_total, raw = pcall(skynet_memory.total)
        if ok_total and type(raw) == "number" and raw == raw and raw ~= math.huge and raw > 0 then
            return raw
        end
    end
    return nil
end

local NODE_CLOSE_GUARD_MT = {
    __close = function(guard)
        if not guard.finished then
            local node_inst = guard.node
            node_inst.state = "failed"
            guard.attempt.succeeded = false
            if node_inst.close_attempt == guard.attempt then
                node_inst.close_attempt = nil
            end
            for _, waiter in ipairs(guard.attempt.waiters) do
                skynet.wakeup(waiter)
            end
        end
    end,
}

local NODE_SHUTDOWN_GUARD_MT = {
    __close = function(guard)
        if not guard.exiting then
            guard.node.shutdown_started = false
        end
    end,
}

---@class base.NodeCloseAttempt
---@field waiters thread[]
---@field succeeded boolean

---@class base.Node
---@field new fun(self: base.Node): base.Node
---@field services {name: string, address: integer, ready: boolean?, closed: boolean?}[]
---@field hotfix_watch helper.HotfixWatch?
---@field control_dir string
---@field state "running"|"closing"|"closed"|"failed"
---@field close_attempt base.NodeCloseAttempt?
---@field shutdown_started boolean
---@field _runtime base.Service?
local Node = class()

Node.commands = {
    shutdown = true,
    metrics = true,
    set_log_level = true,
    list_services = true,
}

Node.closing_commands = {
    list_services = true,
}

function Node:ctor()
    self.services = {}
    self.hotfix_watch = nil
    self.control_dir = "/tmp"
    self.state = "running"
    self.close_attempt = nil
    self.shutdown_started = false
    self._runtime = nil
end

---@param name string
---@param count integer
---@param params table?
---@param registered_name string? 单实例可指定注册名
---@param inject_index boolean? 是否向初始化参数浅拷贝注入 index
---@return integer[]
function Node:_launch(name, count, params, registered_name, inject_index)
    assert(registered_name == nil or count == 1, "显式服务名仅支持单实例")
    local addresses = {}
    for index = 1, count do
        assert(self.state == "running" and not self.shutdown_started, "服务启动已取消")
        local address = skynet.newservice(name)
        local registered = registered_name or string.format(".%s_%d", name, index)
        local service = { name = registered, address = address }
        self.services[#self.services + 1] = service
        skynet.name(registered, address)
        local init_params
        if inject_index then
            init_params = params and table.copy(params) or {}
            init_params.index = index
        else
            init_params = params or {}
        end
        local code = rpc.call_no_timeout(address, "init", init_params)
        assert(code == base_error.succ, "初始化服务失败: " .. registered)
        service.ready = true
        addresses[index] = address
    end
    return addresses
end

---@param name string
---@param count integer
---@param params table?
---@param registered_name string? 单实例可指定注册名
---@return integer[]
function Node:launch(name, count, params, registered_name)
    return self:_launch(name, count, params, registered_name, count > 1)
end

---@param name string
---@param count integer
---@param params table?
---@return integer[]
function Node:launch_indexed(name, count, params)
    return self:_launch(name, count, params, nil, true)
end

---@param start_services fun(instance: base.Node)
function Node:init(start_services)
    local config = require("etc.cfg")
    skynet.register(".main")
    self.control_dir = config.runtime.control_dir
    -- 陈旧的 skynet-stop 由容器入口脚本在启动前清理；此处不删 skynet-stop，
    -- 保证启动途中收到停机信号写入的停服请求在就绪后能立即生效。
    for _, name in ipairs({ "skynet-ready", "skynet-hotfix", "skynet-hotfix-result" }) do
        os.remove(self.control_dir .. "/" .. name)
    end
    if config.runtime.debug_console_port then
        skynet.newservice("skynet_console", "127.0.0.1", config.runtime.debug_console_port, "registry=.main")
    end
    start_services(self)
    self.hotfix_watch = HotfixWatch:new(self)
    assert(io.open(self.control_dir .. "/skynet-ready", "w")):close()
    skynet.fork(function()
        while self.state ~= "closed" do
            if
                (self.state == "running" or self.state == "failed")
                and not self.shutdown_started
                and os.remove(self.control_dir .. "/skynet-stop")
            then
                self:shutdown({})
            elseif self.state == "running" then
                local ok, err = xpcall(function() self:answer_hotfix_request() end, debug.traceback)
                if not ok then log.failure(SERVICE_NAME, "answer_hotfix_request", err) end
            end
            skynet.sleep(20)
        end
    end)
    log.info(SERVICE_NAME, "init", "启动完成 services=%d", #self.services)
end

-- 运维拷入源码后写入请求文件：首行是请求编号，其余每行一个相对节点工作目录的文件路径。
-- 结果依次是请求编号、状态（ok、failed、rejected）和说明；先写临时文件再改名，
-- 运维脚本按请求编号读取，不会读到半份或上一次的结果，并按状态决定是否恢复原文件。
function Node:answer_hotfix_request()
    local request_path = self.control_dir .. "/skynet-hotfix"
    local request = io.open(request_path, "rb")
    if not request then return end
    local content = request:read("a") or ""
    request:close()
    os.remove(request_path)
    local token, paths = nil, {}
    for line in content:gmatch("[^\r\n]+") do
        if token then paths[#paths + 1] = line else token = line end
    end
    local status, summary = "rejected", "热修请求缺少请求编号或文件列表"
    if token and #paths > 0 then
        status, summary = assert(self.hotfix_watch):apply(paths)
    end
    log.info(SERVICE_NAME, "answer_hotfix_request", "热修请求 token=%s status=%s files=%s summary=%s",
        token, status, table.concat(paths, ","), summary)
    local result_path = self.control_dir .. "/skynet-hotfix-result"
    local temp_path = result_path .. ".tmp"
    local output = assert(io.open(temp_path, "wb"))
    assert(output:write(token or "", "\n", status, "\n", summary, "\n"))
    assert(output:close())
    assert(os.rename(temp_path, result_path))
end

---@return string
function Node:status()
    local requests = skynet.request()
    for _, service in ipairs(self.services) do
        requests:add(table.pack(service.address, "lua", "status"))
    end
    local states = {}
    for request, response in requests:select(300) do
        states[request[1]] = response and response[1] == base_error.succ and response[2] or "failed"
    end
    local lines = {}
    for _, service in ipairs(self.services) do
        lines[#lines + 1] = string.format(
            "%s %s %s", service.name, skynet.address(service.address), states[service.address] or "unavailable"
        )
    end
    return table.concat(lines, "\n")
end

---返回全节点已注册服务的地址到注册名映射（供 skynet_console 解析友好服务名）。
---@return table<string, string>
function Node:list_services()
    local result = {
        [skynet.address(skynet.self())] = ".main",
    }
    for _, service in ipairs(self.services) do
        result[skynet.address(service.address)] = service.name
    end
    return result
end

---并行聚合全节点已注册服务的结构化指标，跳过调用方避免自调用死锁。
---@param context base.CommandContext|table?
---@param opts { timeout_ticks: integer? }?
---@return helper.MetricFamily[]
function Node:metrics(context, opts)
    local caller_source
    if type(context) == "table" then
        if context.source ~= nil or context.session ~= nil then
            caller_source = context.source
        elseif opts == nil then
            opts = context
        end
    end

    local timeout_ticks = DEFAULT_METRICS_TIMEOUT_TICKS
    if type(opts) == "table" and opts.timeout_ticks ~= nil then
        assert(
            type(opts.timeout_ticks) == "number" and opts.timeout_ticks > 0 and opts.timeout_ticks % 1 == 0,
            "timeout_ticks 必须是正整数"
        )
        timeout_ticks = opts.timeout_ticks
    end

    local queried = {}
    local requests = skynet.request()
    for _, service in ipairs(self.services) do
        if service.address ~= caller_source then
            queried[#queried + 1] = service
            requests:add(table.pack(service.address, "lua", "metrics", { service = service.name }))
        end
    end

    local raw_responses = {}
    if #queried > 0 then
        for request, response in requests:select(timeout_ticks) do
            raw_responses[request[1]] = response
        end
    end

    local up_seed = Metrics:new()
    up_seed:define("skynet_service_up", "gauge", "Whether a service responded to metrics scrape (1=up, 0=down)")
    local rss_bytes = read_process_rss_bytes()
    if rss_bytes ~= nil then
        up_seed:define(
            "skynet_node_rss_bytes",
            "gauge",
            "Resident set size (VmRSS) of the Skynet node process in bytes"
        )
        up_seed:set("skynet_node_rss_bytes", nil, rss_bytes)
    end
    local jemalloc_bytes = read_jemalloc_bytes()
    if jemalloc_bytes ~= nil then
        up_seed:define(
            "skynet_node_jemalloc_bytes",
            "gauge",
            "Total jemalloc allocated memory of the Skynet node in bytes"
        )
        up_seed:set("skynet_node_jemalloc_bytes", nil, jemalloc_bytes)
    end
    local base_exports = { up_seed:export() }
    if self._runtime then
        base_exports[#base_exports + 1] = self._runtime:collect_builtin_metrics({ service = ".main" })
    end
    local merged = Metrics.merge(base_exports)

    local up = {}
    for _, service in ipairs(queried) do
        local response = raw_responses[service.address]
        if response and response[1] == base_error.succ then
            if type(response[2]) ~= "table" then
                up[service.address] = 0
                log.failure(
                    SERVICE_NAME,
                    "metrics",
                    string.format("service=%s error=指标导出结果必须是 table", service.name)
                )
            else
                local ok, next_merged = pcall(Metrics.merge, { merged, response[2] })
                if ok then
                    merged = next_merged
                    up[service.address] = 1
                else
                    up[service.address] = 0
                    log.failure(
                        SERVICE_NAME,
                        "metrics",
                        string.format("service=%s error=%s", service.name, tostring(next_merged))
                    )
                end
            end
        else
            up[service.address] = 0
        end
    end

    local up_reg = Metrics:new()
    up_reg:define("skynet_service_up", "gauge", "Whether a service responded to metrics scrape (1=up, 0=down)")
    for _, service in ipairs(queried) do
        up_reg:set("skynet_service_up", { service = service.name }, up[service.address] or 0)
    end
    return Metrics.merge({ merged, up_reg:export() })
end

---在 `.main` 设置日志级别并广播到全节点已注册服务。
---@param context base.CommandContext|string|integer?
---@param level ("debug"|"info"|"warn"|"error"|integer)?
---@return { level: "debug"|"info"|"warn"|"error", updated: integer, failed: integer }
function Node:set_log_level(context, level)
    ---@type any
    local target_level = level
    if target_level == nil and (type(context) == "string" or type(context) == "number") then
        target_level = context
    end
    local applied = log.set_level(target_level)

    local requests = skynet.request()
    for _, service in ipairs(self.services) do
        requests:add(table.pack(service.address, "lua", "set_log_level", applied))
    end

    local succeeded = {}
    if #self.services > 0 then
        for request, response in requests:select(DEFAULT_LOG_LEVEL_TIMEOUT_TICKS) do
            if response and response[1] == base_error.succ then
                succeeded[request[1]] = true
            end
        end
    end

    local updated = 1
    local failed = 0
    for _, service in ipairs(self.services) do
        if succeeded[service.address] then
            updated = updated + 1
        else
            failed = failed + 1
            log.warn(SERVICE_NAME, "set_log_level", "更新服务日志级别失败 service=%s", service.name)
        end
    end
    log.info(SERVICE_NAME, "set_log_level", "日志级别已切换 level=%s updated=%d failed=%d", applied, updated, failed)
    return {
        level = applied,
        updated = updated,
        failed = failed,
    }
end

---@param opts { force_all: boolean? }?
---@return boolean
function Node:close(opts)
    if self.state == "closed" then
        return true
    end
    if self.state == "closing" then
        local attempt = assert(self.close_attempt)
        local co = coroutine.running()
        attempt.waiters[#attempt.waiters + 1] = co
        skynet.wait(co)
        return attempt.succeeded
    end
    local force_all = type(opts) == "table" and opts.force_all == true
    self.state = "closing"
    local attempt = { waiters = {}, succeeded = false }
    self.close_attempt = attempt
    local close_guard <close> = setmetatable({
        node = self,
        attempt = attempt,
        finished = false,
    }, NODE_CLOSE_GUARD_MT)
    local _ = close_guard
    os.remove(self.control_dir .. "/skynet-ready")
    local succeeded = true
    local failed_service = nil
    local started = skynet.now()
    if self.hotfix_watch then
        self.hotfix_watch:close()
    end
    for index = #self.services, 1, -1 do
        local service = self.services[index]
        if not service.closed then
            local code, closed = rpc.call_no_timeout(service.address, "close")
            service.closed = code == base_error.succ and closed == true
            if not service.closed then
                succeeded = false
                failed_service = service.name
                log.failure(SERVICE_NAME, "close", string.format(
                    "name=%s address=%s code=%s elapsed_ticks=%s",
                    service.name, skynet.address(service.address), code, skynet.now() - started
                ))
                if not force_all then
                    break
                end
            end
        end
    end
    self.state = succeeded and "closed" or "failed"
    attempt.succeeded = succeeded
    self.close_attempt = nil
    close_guard.finished = true
    for _, waiter in ipairs(attempt.waiters) do
        skynet.wakeup(waiter)
    end
    if succeeded then
        log.info(SERVICE_NAME, "close", "清理完成 succeeded=true elapsed_ticks=%s", skynet.now() - started)
    else
        log.failure(SERVICE_NAME, "close", string.format(
            "清理未完成 failed_service=%s elapsed_ticks=%s",
            tostring(failed_service or "unknown"),
            skynet.now() - started
        ))
    end
    return succeeded
end

---@param _ base.CommandContext
---@return boolean
function Node:shutdown(_)
    if self.shutdown_started then
        return true
    end
    self.shutdown_started = true
    skynet.fork(function()
        local shutdown_guard <close> = setmetatable({
            node = self,
            exiting = false,
        }, NODE_SHUTDOWN_GUARD_MT)
        local ok_close, res = xpcall(self.close, debug.traceback, self)
        local succeeded = ok_close and res == true
        if not succeeded then
            -- 清除关服进行期间可能收到的重复 skynet-stop，避免失败暂停态在下一轮轮询被自动重放。
            os.remove(self.control_dir .. "/skynet-stop")
            self.shutdown_started = false
            log.failure(
                SERVICE_NAME,
                "shutdown",
                ok_close
                and "优雅关服失败，保留当前服务与未关闭依赖待人工排查后重试或强杀"
                or ("优雅关服异常，保留当前服务与未关闭依赖待人工排查后重试或强杀 err=" .. tostring(res))
            )
            return
        end
        shutdown_guard.exiting = true
        -- 节点拥有整个进程；业务资源回收后直接退出，避免 ABORT 并发销毁 VM 和 C 模块。
        skynet.sleep(1)
        os.exit(0)
    end)
    return true
end

local node = { Node = Node }

---@param start_services fun(instance: base.Node)
function node.init(start_services)
    assert(type(start_services) == "function", "节点启动回调必须是 function")
    skynet.start(function()
        local instance = require("node").Node:new()
        local runtime = Service:new(instance)
        instance._runtime = runtime
        hotfix.install_debug_command()
        skynet.dispatch("lua", function(...)
            runtime:dispatch(...)
        end)
        local ok, err = xpcall(function()
            runtime:invoke({ source = skynet.self(), session = 0 }, "init", start_services)
        end, debug.traceback)
        if not ok then
            log.failure(SERVICE_NAME, "init", err)
            pcall(instance.close, instance, { force_all = true })
            skynet.sleep(1)
            os.exit(1)
        end
    end)
end

return node
