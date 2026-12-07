local Frame = require("network.frame")
local Fragments = require("network.fragments")
local class = require("class")
local skynet = require("skynet")
local websocket = require("http.websocket")
local httpc = require("http.httpc")
local cjson = require("cjson")
local crypt = require("skynet.crypt")
local Protocol = require("testkit.wire_protocol")
local support = require("testkit.support")

---@class integration.AgentSocket
---@field new fun(self: integration.AgentSocket, url: string): integration.AgentSocket
---@field url string
---@field id? integer
---@field protocol network.Protocol
---@field events table[]
---@field closed boolean
---@field close_code? integer
---@field failure? string
---@field next_message_id? integer
local AgentSocket = class()

function AgentSocket:ctor(url)
    self.url = url
    self.id = nil
    self.protocol = Protocol:new()
    self.protocol:init()
    self.events = {}
    self.fragment = {}
    self.closed = false
    self.close_code = nil
    self.failure = nil
    self.next_message_id = 1
end

function AgentSocket:_read()
    local ok, failure = xpcall(function()
        while not self.closed do
            local data, close_payload = websocket.read(self.id)
            if data == false then
                self.close_code = #close_payload >= 2 and string.unpack(">I2", close_payload) or 1005
                self.closed = true
                return
            end
            local packet, err_kind, err_msg = Fragments.receive(self.fragment, data)
            assert(not err_kind, err_msg or "收到无效分片消息")
            if packet then
                local message_id, name, payload = self.protocol:decode_msg(packet)
                self.events[#self.events + 1] = { name = name, message_id = message_id, payload = payload }
            end
        end
    end, debug.traceback)
    if not ok and not self.closed then
        self.failure = tostring(failure)
        self.close_code = 1006
        self.closed = true
        if not websocket.is_close(self.id) then websocket.close(self.id) end
    end
end

function AgentSocket:connect(headers)
    local request_headers = {}
    if type(headers) == "table" then
        for key, value in pairs(headers) do
            request_headers[key] = value
        end
    end
    -- Skynet http.websocket.connect 默认把不含端口的 host_addr 填入 Host，补齐 URL authority 以对齐浏览器/代理行为。
    if request_headers.Host == nil then
        local authority = self.url:match("^wss?://([^/]+)")
        if authority then request_headers.Host = authority end
    end
    self.id = websocket.connect(self.url, request_headers, 500)
    skynet.fork(function() self:_read() end)
    return self
end

function AgentSocket:allocate_message_id()
    local id = assert(self.next_message_id, "Agent 消息 ID 已耗尽")
    self.next_message_id = id < 0xffffffff and id + 1 or nil
    return id
end

function AgentSocket:send_frame(data, format)
    assert(self.id and not self.closed, "Agent WebSocket 尚未连接或已经关闭")
    local mask = string.unpack(">I4", crypt.randomkey())
    websocket.write(self.id, data, format or "binary", mask)
end

function AgentSocket:send_request(id, name, args)
    local packet = self.protocol:encode_msg(id, name, args or {})
    assert(#packet <= Frame.limits().max_message_bytes, "业务消息超过整包上限")
    Fragments.write(packet, function(frame)
        self:send_frame(frame)
    end)
end

function AgentSocket:wait_for(predicate, timeout_ticks)
    return support.until_true(function()
        for index, event in ipairs(self.events) do
            if predicate(event) then return table.remove(self.events, index) end
        end
        assert(not self.closed, self.failure or "等待 Agent 响应时连接已经关闭")
    end, "等待 Agent 响应超时，未消费事件数=" .. #self.events, timeout_ticks or 500)
end

function AgentSocket:wait_for_close(timeout_ticks)
    support.until_true(function() return self.closed end, "等待 Agent WebSocket 关闭超时", timeout_ticks or 500)
    return self.close_code
end

function AgentSocket:close()
    if self.closed then return end
    self.closed = true
    self.close_code = 1000
    if self.id then websocket.close(self.id, 1000) end
end

function AgentSocket:request(name, args)
    local id = self:allocate_message_id()
    self:send_request(id, name, args)
    local response = name:gsub("Req$", "Res")
    return self:wait_for(function(event)
        return event.message_id == id and (event.name == response or event.name == "RoutingError")
    end).payload
end

function AgentSocket:history(id, before)
    local result = self:request("AgentSessionHistoryReq", { session_id = id, before = before })
    support.equal(result.ret, 1)
    return result.chat_session.session
end

function AgentSocket:wait_run(run_id, timeout_ticks)
    return self:wait_for(function(event)
        if event.name ~= "AgentSessionUpdatedNtf" then return false end
        local session = event.payload.chat_session.session
        return session.run_id == "" and session.messages[#session.messages].run_id == run_id
    end, timeout_ticks).payload.chat_session.session
end

function AgentSocket:cloud_project()
    local result = self:request("AgentCloudProjectCreateReq", { name = "验收项目" })
    support.equal(result.ret, 1, "创建项目失败")
    return result.name
end

function AgentSocket:send_message(session_id, text, timeout_ticks)
    local result = self:request("AgentChatReq", {
        session_id = session_id,
        text = text,
        cloud_project = not session_id and self:cloud_project() or nil
    })
    support.equal(result.ret, 1, "发送消息失败")
    return self:wait_run(result.chat_session.session.run_id, timeout_ticks)
end

local M = { AgentSocket = AgentSocket }

M.fixture_password = "isolated-fixture-password"

---@param url string
---@param action string
---@param payload table?
---@param opts { cookie?: string, bearer?: string, bearer_mode?: boolean, headers?: table }?
function M.auth_post(url, action, payload, opts)
    opts = opts or {}
    local host = assert(url:match("^ws://([^/]+)") or url:match("^http://([^/]+)"), "无法解析网关地址: " .. tostring(url))
    local recv = {}
    local headers = {
        ["content-type"] = "application/json",
        ["x-skynet-auth"] = "1",
    }
    if opts.bearer_mode then headers["x-skynet-auth-mode"] = "bearer" end
    if opts.bearer then headers.authorization = "Bearer " .. opts.bearer end
    if opts.cookie then headers.cookie = opts.cookie end
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    local status, body = httpc.request("POST", host, "/auth/" .. action, recv, headers,
        payload and cjson.encode(payload) or "")
    local ok, decoded = pcall(cjson.decode, body)
    return status, ok and decoded or body, recv["set-cookie"]
end

function M.open_account(url, username, password, create, opts)
    opts = opts or {}
    local status, auth = M.auth_post(url, "login", {
        username = username,
        password = password,
        remember_me = opts.remember_me == true,
    }, { bearer_mode = true })
    if (status ~= 200 or not auth or auth.ok ~= true) and create then
        status, auth = M.auth_post(url, "register", {
            username = username,
            password = password,
            bootstrap_key = opts.bootstrap_key,
            remember_me = opts.remember_me == true,
        }, { bearer_mode = true })
    end
    if status ~= 200 or not auth or auth.ok ~= true then
        error("HTTP 认证失败 status=" .. tostring(status) .. " msg=" .. tostring(auth and auth.message), 2)
    end
    local client = AgentSocket:new(url):connect({ Authorization = "Bearer " .. auth.token })
    client.auth_token = auth.token
    local result = {
        ret = 1,
        identity = { username = auth.username, user_id = auth.user_id },
        gateway_version = auth.gateway_version,
    }
    return client, result
end

function M.login(url, username, password)
    username = username or "probe-" .. crypt.hexencode(crypt.randomkey())
    local client, result = M.open_account(url, username, password or M.fixture_password, password == nil)
    local snapshot = client:request("AgentSnapshotReq").snapshot
    support.equal(snapshot.user_id, result.identity.user_id)
    return client, snapshot, username
end

return M
