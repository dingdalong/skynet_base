local class = require("class")
local cluster = require("skynet.cluster")
local skynet = require("skynet")
local config = require("etc.cfg")
local crypt = require("skynet.crypt")
local Pool = require("helper.service_pool")
local Protocol = require("network.protocol")
local rpc = require("rpc")
local error_code = require("error_code")

---@class app_endpoint.Service
---@field app string
---@field version string?
---@field generation string
---@field workers helper.ServicePool
---@field codec network.Protocol
---@field queue table<integer, table>
---@field first integer
---@field last integer
---@field draining boolean
---@field drained boolean
---@field closed boolean
local Endpoint = class()

Endpoint.commands = {
    hello = true,
    request = true,
    disconnect = true,
    publish = true,
    events = true,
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
    self.draining = false
    self.drained = false
    self.closed = false
end

function Endpoint:init(params)
    self.app = params.app
    self.version = require("helper.node_version").read()
    self.generation = crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
    self.workers = Pool:new(params.workers)
    self.codec:init(self.app)
    self.codec:validate()
    cluster.register("application")
    local port = assert(params.port, "缺少应用集群监听端口")
    skynet.fork(function()
        local center = cluster.proxy("center", "@center")
        while not self.draining and not self.closed do
            rpc.call(center, "register", self.app, config.application.key, port, self.generation)
            skynet.sleep(100)
        end
    end)
end

function Endpoint:close()
    self.closed = true
    return true
end

function Endpoint:hello(_, key)
    check_key(key)
    return self.app, self.generation, #self.workers.addresses, self.first - 1, self.version
end

function Endpoint:request(_, key, generation, identity, connection, body, draining)
    check_key(key)
    assert(generation == self.generation, "应用代次已失效")
    local name, args = self.codec:decode_body(body, "Req")
    local code, result = rpc.call_no_timeout(self.workers:select(identity.username), "handle_request",
        identity, connection, name, args, self.draining or draining)
    assert(code == error_code.succ and type(result) == "table", "应用请求处理失败")
    return self.codec:encode_body(name:gsub("Req$", "Res"), result)
end

function Endpoint:disconnect(_, key, generation, identity, connection)
    check_key(key)
    if generation == self.generation then
        rpc.send(self.workers:select(identity.username), "disconnect", identity, connection)
    end
end

function Endpoint:publish(context, username, name, args, connection)
    assert(context.source == self.workers:select(username) and name:sub(-3) == "Ntf", "应用通知来源无效")
    assert(self.last - self.first < 8192, "应用通知队列已满")
    local payload = self.codec:encode_body(name, args)
    self.last = self.last + 1
    self.queue[self.last] = { username = username, connection = connection, body = payload }
end

function Endpoint:events(_, key, generation, acknowledged)
    check_key(key)
    assert(generation == self.generation and acknowledged <= self.last, "应用通知游标已失效")
    while self.first <= acknowledged do
        self.queue[self.first] = nil
        self.first = self.first + 1
    end
    local events = {}
    for position = self.first, math.min(self.last, self.first + 31) do
        events[#events + 1] = self.queue[position]
    end
    return self.first, events
end

function Endpoint:drain(_, key, generation)
    check_key(key)
    assert(generation == self.generation, "应用代次已失效")
    self.draining = true
    for _, address in ipairs(self.workers.addresses) do
        local code, done = rpc.call_no_timeout(address, "drain")
        assert(code == error_code.succ and done, "应用排空失败")
    end
    self.drained = true
    return self.last
end

function Endpoint:finish(_, key, generation)
    check_key(key)
    assert(self.drained and generation == self.generation, "应用尚未完成排空")
    return rpc.send(".main", "shutdown") == error_code.succ
end

return Endpoint
