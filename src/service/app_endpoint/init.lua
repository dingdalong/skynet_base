local class = require("class")
local cluster = require("skynet.cluster")
local skynet = require("skynet")
local config = require("etc.cfg")
local crypt = require("skynet.crypt")
local Pool = require("helper.service_pool")
local Protocol = require("network.protocol")
local nodes = require("network.nodes")
local rpc = require("rpc")
local log = require("log")
local error_code = require("error_code")

local MAX_QUEUE_SIZE = 4096
local MAX_PUBLISH_BATCH = 32
local MAX_PUBLISH_BATCH_BYTES = 192 * 1024
local PUBLISH_TIMEOUT_TICKS = 200
local DRAIN_FLUSH_TIMEOUT_TICKS = 500

---@class app_endpoint.Service
---@field app string? 应用 ID
---@field version string? 应用版本号
---@field generation string? 当前实例代次
---@field workers helper.ServicePool? 业务工作服务池
---@field codec network.Protocol 应用协议编解码器
---@field queue table<integer, table> 待直推 Gateway 的有界通知队列
---@field first integer 队头下标
---@field last integer 队尾下标
---@field gateway_endpoint string? 当前 Gateway 集群地址
---@field gateway integer? 当前 Gateway 集群代理地址
---@field center integer? App Center 集群代理地址
---@field port integer? 本节点集群监听端口
---@field sender_co thread? 等待唤醒的通知发送协程
---@field sending boolean 发送协程是否正在执行一次远端推送
---@field dropped_notifications integer 队列满时丢弃的通知累计计数
---@field draining boolean 是否已进入排空阶段
---@field drained boolean 是否已完成排空
---@field closed boolean 是否已关闭
local Endpoint = class()

Endpoint.commands = {
    hello = true,
    request = true,
    publish = true,
    drain = true,
    finish = true,
}

---@param key any
local function check_key(key)
    assert(config.application and config.application.key and key == config.application.key, "无效的应用凭据")
end

function Endpoint:ctor()
    self.app = nil
    self.version = nil
    self.generation = nil
    self.workers = nil
    self.codec = Protocol:new()
    self.queue = {}
    self.first = 1
    self.last = 0
    self.gateway_endpoint = nil
    self.gateway = nil
    self.center = nil
    self.port = nil
    self.sender_co = nil
    self.sending = false
    self.dropped_notifications = 0
    self.draining = false
    self.drained = false
    self.closed = false
end

function Endpoint:_wake_sender()
    local co = self.sender_co
    if co then
        self.sender_co = nil
        skynet.wakeup(co)
    end
end

function Endpoint:_set_gateway(endpoint)
    if self.gateway_endpoint == endpoint and self.gateway then return end
    local ok, proxy = pcall(function()
        cluster.reload({ gateway = endpoint })
        skynet.call(skynet.uniqueservice("clusterd"), "lua", "sender", "gateway")
        return cluster.proxy("gateway", "@gateway")
    end)
    if ok and proxy then
        self.gateway_endpoint = endpoint
        self.gateway = proxy
        self:_wake_sender()
    else
        log.failure("app_endpoint", "set_gateway endpoint=" .. tostring(endpoint), proxy)
    end
end

function Endpoint:_reset_gateway(expected_endpoint)
    if expected_endpoint and self.gateway_endpoint ~= expected_endpoint then return end
    self.gateway = nil
    self.gateway_endpoint = nil
    pcall(cluster.reload, { gateway = false })
end

function Endpoint:_sender_step()
    if self.first <= self.last and self.gateway then
        local batch, bytes = {}, 0
        while self.first <= self.last and #batch < MAX_PUBLISH_BATCH do
            local item = self.queue[self.first]
            local size = #item.body
            if #batch > 0 and bytes + size > MAX_PUBLISH_BATCH_BYTES then
                break
            end
            self.queue[self.first] = nil
            self.first = self.first + 1
            batch[#batch + 1] = item
            bytes = bytes + size
        end
        local gateway, endpoint = self.gateway, self.gateway_endpoint
        self.sending = true
        local code, accepted = rpc.call_timeout(PUBLISH_TIMEOUT_TICKS, gateway, "publish_batch",
            self.app, self.generation, config.application.key, batch)
        self.sending = false
        if code ~= error_code.succ then
            log.failure("app_endpoint", "publish app=" .. tostring(self.app),
                string.format("code=%s count=%d", tostring(code), #batch))
            if not self.closed then
                self:_reset_gateway(endpoint)
            end
        elseif accepted == false then
            log.failure("app_endpoint", "publish rejected app=" .. tostring(self.app),
                "count=" .. tostring(#batch))
        end
    else
        if self.draining and not self.gateway then
            local discarded = self.last - self.first + 1
            if discarded > 0 then
                log.failure("app_endpoint", "drain discard app=" .. tostring(self.app),
                    "count=" .. tostring(discarded))
            end
            self.queue, self.first, self.last = {}, 1, 0
        end
        self.sender_co = coroutine.running()
        skynet.wait(self.sender_co)
        self.sender_co = nil
    end
end

function Endpoint:_heartbeat_once()
    if not self.center then
        local ok, proxy = pcall(cluster.proxy, "center", "@center")
        if not ok or not proxy then
            log.failure("app_endpoint", "center_proxy app=" .. tostring(self.app), proxy)
            return
        end
        self.center = proxy
    end
    local code, accepted, gateway_endpoint = rpc.call(
        self.center, "register", self.app, config.application.key, self.port, self.generation
    )
    if code ~= error_code.succ then
        if nodes.reconnect then nodes.reconnect("center") end
        return
    end
    if accepted
        and type(gateway_endpoint) == "string" and gateway_endpoint ~= ""
    then
        self:_set_gateway(gateway_endpoint)
    end
end

function Endpoint:init(params)
    self.app = params.app
    self.version = require("helper.node_version").read()
    self.generation = crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
    self.workers = Pool:new(params.workers)
    self.codec:init(self.app)
    self.codec:validate()
    cluster.register("application")
    self.port = assert(params.port, "缺少应用集群监听端口")
    log.info("app_endpoint", "init", "app=%s port=%d workers=%d",
        tostring(self.app), self.port, #self.workers.addresses)
    skynet.fork(function()
        while not self.closed do
            local ok, err = pcall(self._sender_step, self)
            if not ok then log.failure("app_endpoint", "sender", err) end
        end
    end)
    skynet.fork(function()
        while not self.draining and not self.closed do
            local ok, err = pcall(self._heartbeat_once, self)
            if not ok then log.failure("app_endpoint", "heartbeat", err) end
            skynet.sleep(100)
        end
    end)
end

function Endpoint:close()
    self.closed = true
    self:_wake_sender()
    return true
end

function Endpoint:hello(_, key)
    check_key(key)
    return self.app, self.generation, #self.workers.addresses, self.version
end

---转发业务请求到用户所属工作服务；正常返回编码后的响应体，排空或关闭期间静默返回 `nil, error_code.server_busy` 供网关转为可重试的“应用服务已下线”。
---@param _ base.CommandContext
---@param key string
---@param generation string
---@param identity table
---@param body string
---@return string? response_body
---@return error_code? err_code
function Endpoint:request(_, key, generation, identity, body)
    check_key(key)
    assert(generation == self.generation, "应用代次已失效")
    if self.draining or self.closed then
        return nil, error_code.server_busy
    end
    local name, args = self.codec:decode_body(body, "Req")
    local code, result = rpc.call_no_timeout(self.workers:select(identity.username), "handle_request",
        identity, name, args)
    assert(code == error_code.succ and type(result) == "table", "应用请求处理失败")
    return self.codec:encode_body(name:gsub("Req$", "Res"), result)
end

function Endpoint:publish(context, username, name, args)
    assert(context.source == self.workers:select(username) and name:sub(-3) == "Ntf", "应用通知来源无效")
    local payload = self.codec:encode_body(name, args)
    if self.last - self.first + 1 >= MAX_QUEUE_SIZE then
        self.queue[self.first] = nil
        self.first = self.first + 1
        self.dropped_notifications = self.dropped_notifications + 1
        if self.dropped_notifications == 1 or self.dropped_notifications % 100 == 0 then
            log.failure("app_endpoint", "queue_overflow app=" .. tostring(self.app),
                "dropped=" .. tostring(self.dropped_notifications))
        end
    end
    self.last = self.last + 1
    self.queue[self.last] = { username = username, body = payload }
    self:_wake_sender()
end

function Endpoint:drain(_, key, generation)
    check_key(key)
    assert(generation == self.generation, "应用代次已失效")
    self.draining = true
    for _, address in ipairs(self.workers.addresses) do
        local code, done = rpc.call_no_timeout(address, "drain")
        assert(code == error_code.succ and done, "应用排空失败")
    end
    -- 排空时尽力在超时内推完缓存通知，Gateway 不可达时由发送协程直接丢弃并结束等待。
    local deadline = skynet.now() + DRAIN_FLUSH_TIMEOUT_TICKS
    self:_wake_sender()
    while (self.first <= self.last or self.sending) and skynet.now() < deadline do
        skynet.sleep(1)
    end
    local remaining = self.last - self.first + 1
    if remaining > 0 or self.sending then
        log.failure("app_endpoint", "drain_timeout app=" .. tostring(self.app),
            string.format("remaining=%d sending=%s", remaining, tostring(self.sending)))
    end
    self.drained = true
    return true
end

function Endpoint:finish(_, key, generation)
    check_key(key)
    assert(self.drained and generation == self.generation, "应用尚未完成排空")
    return rpc.send(".main", "shutdown") == error_code.succ
end

return Endpoint
