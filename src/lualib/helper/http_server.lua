local class = require("class")
local log = require("log")
local HttpRouter = require("helper.http_router")

local DEFAULT_HOST = "127.0.0.1"
local DEFAULT_MAX_BODY_BYTES = 1024 * 1024
local DEFAULT_READ_TIMEOUT_SEC = 5
local DEFAULT_MAX_CONNECTIONS = 64

local STATUS_ERROR_NAMES = {
    [400] = "bad_request",
    [404] = "not_found",
    [405] = "method_not_allowed",
    [413] = "payload_too_large",
    [500] = "internal_error",
    [501] = "not_implemented",
    [505] = "http_version_not_supported",
}

---@class helper.HttpRequest
---@field method string 大写 HTTP 方法
---@field raw_url string 原始请求路径与查询串（保留未解码形态供签名校验）
---@field path string 原始路径段（不含 `?` 与查询串）
---@field raw_query string 原始查询串（不含前导 `?`）
---@field query table<string, string|string[]> 解析后的查询参数表
---@field headers table<string, string|string[]> 小写键请求头
---@field body string 请求体原文
---@field params table<string, string> 路由路径参数表
---@field remote_addr string? 客户端地址

---@class helper.HttpResponse
---@field status integer HTTP 状态码
---@field headers table<string, string|string[]>? 响应头
---@field body string? 响应体

---@class helper.HttpServerDeps
---@field skynet table?
---@field socket table?
---@field httpd table?
---@field sockethelper table?
---@field json table?

---@class helper.HttpServerOptions
---@field host string? 监听地址，默认 `"127.0.0.1"`
---@field port integer 监听端口（0 表示由系统分配临时端口）
---@field router helper.HttpRouter? 路由器（与 `handler` 二选一）
---@field handler helper.HttpHandler? 直接回调处理器（与 `router` 二选一）
---@field max_body_bytes integer? 最大请求体字节数，默认 1 MiB
---@field read_timeout_sec number? 读请求超时秒数，默认 5（0 表示禁用超时）
---@field max_connections integer? 最大并发连接数，默认 64
---@field log_tag string? 日志标签，默认 `"http_server"`
---@field deps helper.HttpServerDeps? 单元测试依赖注入
---@field skynet table? 可选直接注入 skynet
---@field socket table? 可选直接注入 skynet.socket
---@field httpd table? 可选直接注入 http.httpd
---@field sockethelper table? 可选直接注入 http.sockethelper
---@field json table? 可选直接注入 cjson.safe

---@class helper.HttpServer
---@field new fun(self: helper.HttpServer, opts: helper.HttpServerOptions): helper.HttpServer
---@field host string 监听主机
---@field port integer 配置的监听端口
---@field listen_addr string? 实际绑定的监听地址
---@field listen_port integer? 实际绑定的监听端口
---@field router helper.HttpRouter? 路由器
---@field handler helper.HttpHandler? 直接回调处理器
---@field max_body_bytes integer 请求体字节上限
---@field read_timeout_sec number 读超时秒数
---@field max_connections integer 并发连接上限
---@field log_tag string 日志标签
---@field listen_fd integer? 监听套接字句柄
---@field active_fds table<integer, "pending"|"starting"|"started"|"start_failed"> 活跃连接状态表
---@field active_count integer 当前活跃连接计数
---@field started boolean 是否已开始监听
---@field closed boolean 是否已关闭
---@field _deps helper.HttpServerDeps 注入依赖表
local HttpServer = class()

-- 连接清理守卫共享单一元表，所有清理逻辑经动态方法查找，兼容热更新并避免逐连接分配元表。
local connection_guard_mt = {
    __close = function(guard)
        guard.server:_release_connection(guard.fd)
    end,
}

local read_state_guard_mt = {
    __close = function(state)
        state.reading = false
    end,
}

---@param value any
---@param null_sentinel any
---@return any
local function strip_json_null(value, null_sentinel)
    if null_sentinel ~= nil and value == null_sentinel then
        return nil
    end
    if type(value) == "table" then
        for key, item in pairs(value) do
            if null_sentinel ~= nil and item == null_sentinel then
                value[key] = nil
            elseif type(item) == "table" then
                strip_json_null(item, null_sentinel)
            end
        end
    end
    return value
end

---@param socket table
---@param fd integer
local function close_unstarted_fd(socket, fd)
    if type(socket.close_fd) == "function" then
        local ok = pcall(socket.close_fd, fd)
        if ok then
            return
        end
    end
    pcall(socket.close, fd)
end

---@param status integer
local function assert_valid_status(status)
    assert(
        type(status) == "number" and status % 1 == 0 and status >= 100 and status <= 599,
        "HTTP 状态码必须是 100 到 599 的整数"
    )
end

---@param headers table<string, string|string[]>?
---@return table<string, string|string[]>
local function copy_headers(headers)
    local out = {}
    if headers then
        for key, value in pairs(headers) do
            out[key] = value
        end
    end
    return out
end

---@param headers table<string, string|string[]>
---@param target_lower string
---@return boolean
local function has_header(headers, target_lower)
    for key in pairs(headers) do
        if type(key) == "string" and key:lower() == target_lower then
            return true
        end
    end
    return false
end

---@param json_mod table
---@param status integer
---@param payload any
---@param extra_headers table<string, string|string[]>?
---@return helper.HttpResponse
local function build_json_response(json_mod, status, payload, extra_headers)
    assert_valid_status(status)
    local encoded, err = json_mod.encode(payload)
    assert(type(encoded) == "string", "JSON 编码失败: " .. tostring(err))
    local out_headers = copy_headers(extra_headers)
    if not has_header(out_headers, "content-type") then
        out_headers["Content-Type"] = "application/json; charset=utf-8"
    end
    return {
        status = status,
        headers = out_headers,
        body = encoded,
    }
end

---构造 JSON HTTP 响应表。
---@param status integer
---@param payload any
---@param extra_headers table<string, string|string[]>?
---@return helper.HttpResponse
function HttpServer.json_response(status, payload, extra_headers)
    return build_json_response(require("cjson.safe"), status, payload, extra_headers)
end

---构造纯文本 HTTP 响应表。
---@param status integer
---@param text string?
---@param content_type string? 默认 `"text/plain; charset=utf-8"`
---@param extra_headers table<string, string|string[]>?
---@return helper.HttpResponse
function HttpServer.text_response(status, text, content_type, extra_headers)
    assert_valid_status(status)
    local out_headers = copy_headers(extra_headers)
    if content_type ~= nil then
        assert(type(content_type) == "string" and content_type ~= "", "Content-Type 必须是非空字符串")
        for key in pairs(out_headers) do
            if type(key) == "string" and key:lower() == "content-type" then
                out_headers[key] = nil
            end
        end
        out_headers["Content-Type"] = content_type
    elseif not has_header(out_headers, "content-type") then
        out_headers["Content-Type"] = "text/plain; charset=utf-8"
    end
    return {
        status = status,
        headers = out_headers,
        body = text == nil and "" or tostring(text),
    }
end

---使用 `cjson.safe` 安全解码 JSON 请求体，并将 `cjson.null` 递归归一化为 `nil`。
---@param body string?
---@return any value
---@return string? err
function HttpServer.decode_json(body)
    if type(body) ~= "string" or body == "" then
        return nil, "empty_body"
    end
    local json_mod = require("cjson.safe")
    local decoded, err = json_mod.decode(body)
    if err ~= nil then
        return nil, tostring(err)
    end
    if decoded == nil then
        return nil, "invalid_json"
    end
    return strip_json_null(decoded, json_mod.null), nil
end

---@param opts helper.HttpServerOptions
function HttpServer:ctor(opts)
    assert(type(opts) == "table", "HttpServer 选项必须是 table")
    local host = opts.host or DEFAULT_HOST
    assert(type(host) == "string" and host ~= "", "HttpServer host 必须是非空字符串")
    assert(
        type(opts.port) == "number" and opts.port % 1 == 0 and opts.port >= 0 and opts.port <= 65535,
        "HttpServer port 必须是 0 到 65535 的整数"
    )
    assert(opts.router ~= nil or type(opts.handler) == "function", "HttpServer 必须提供 router 或 handler")
    if opts.router ~= nil then
        assert(type(opts.router) == "table" and type(opts.router.match) == "function", "HttpServer router 必须提供 match 方法")
    end
    if opts.handler ~= nil then
        assert(type(opts.handler) == "function", "HttpServer handler 必须是 function")
    end

    local max_body_bytes = opts.max_body_bytes
    if max_body_bytes == nil then
        max_body_bytes = DEFAULT_MAX_BODY_BYTES
    else
        assert(
            type(max_body_bytes) == "number" and max_body_bytes % 1 == 0 and max_body_bytes >= 0,
            "HttpServer max_body_bytes 必须是非负整数"
        )
    end

    local read_timeout_sec = opts.read_timeout_sec
    if read_timeout_sec == nil then
        read_timeout_sec = DEFAULT_READ_TIMEOUT_SEC
    else
        assert(
            type(read_timeout_sec) == "number" and read_timeout_sec >= 0 and read_timeout_sec < math.huge,
            "HttpServer read_timeout_sec 必须是有限非负数"
        )
    end

    local max_connections = opts.max_connections
    if max_connections == nil then
        max_connections = DEFAULT_MAX_CONNECTIONS
    else
        assert(
            type(max_connections) == "number" and max_connections % 1 == 0 and max_connections >= 1,
            "HttpServer max_connections 必须是正整数"
        )
    end

    local log_tag = opts.log_tag or "http_server"
    assert(type(log_tag) == "string" and log_tag ~= "", "HttpServer log_tag 必须是非空字符串")

    local dep_source = opts.deps or opts
    self.host = host
    self.port = opts.port
    self.listen_addr = nil
    self.listen_port = nil
    self.router = opts.router
    self.handler = opts.handler
    self.max_body_bytes = max_body_bytes
    self.read_timeout_sec = read_timeout_sec
    self.max_connections = max_connections
    self.log_tag = log_tag
    self.listen_fd = nil
    self.active_fds = {}
    self.active_count = 0
    self.started = false
    self.closed = false
    self._deps = {
        skynet = dep_source.skynet,
        socket = dep_source.socket,
        httpd = dep_source.httpd,
        sockethelper = dep_source.sockethelper,
        json = dep_source.json,
    }
end

---@return table
function HttpServer:_skynet()
    return self._deps.skynet or require("skynet")
end

---@return table
function HttpServer:_socket()
    return self._deps.socket or require("skynet.socket")
end

---@return table
function HttpServer:_httpd()
    return self._deps.httpd or require("http.httpd")
end

---@return table
function HttpServer:_sockethelper()
    return self._deps.sockethelper or require("http.sockethelper")
end

---@return table
function HttpServer:_json()
    return self._deps.json or require("cjson.safe")
end

---@param status integer
---@param payload any
---@param extra_headers table<string, string|string[]>?
---@return helper.HttpResponse
function HttpServer:_json_response(status, payload, extra_headers)
    return build_json_response(self:_json(), status, payload, extra_headers)
end

---@return integer
function HttpServer:active_connections()
    return self.active_count
end

---开始监听并接受 HTTP 连接。
---@return integer listen_fd
---@return string listen_addr
---@return integer listen_port
function HttpServer:start()
    assert(not self.started, "HttpServer 已启动")
    assert(not self.closed, "HttpServer 已关闭")
    local socket = self:_socket()
    local fd, addr, port = socket.listen(self.host, self.port)
    assert(fd, "HttpServer 监听失败")
    if self.closed then
        close_unstarted_fd(socket, fd)
        error("HttpServer 启动期间已关闭")
    end
    local started_fd, start_err = socket.start(fd, function(client_fd, remote_addr)
        self:_on_accept(client_fd, remote_addr)
    end)
    if not started_fd then
        close_unstarted_fd(socket, fd)
        if self.closed then
            error("HttpServer 启动期间已关闭")
        end
        error("HttpServer 启动监听失败: " .. tostring(start_err))
    end
    if self.closed then
        pcall(socket.close, fd)
        error("HttpServer 启动期间已关闭")
    end
    self.listen_fd = fd
    self.listen_addr = addr or self.host
    self.listen_port = port or self.port
    self.started = true
    return self.listen_fd, self.listen_addr, self.listen_port
end

---关闭监听套接字并向所有活跃连接发出 shutdown，避免与读协程发生 `socket.close` 竞争。
function HttpServer:close()
    if self.closed then
        return
    end
    self.closed = true
    local socket = self:_socket()
    if self.listen_fd ~= nil then
        local listen_fd = self.listen_fd
        self.listen_fd = nil
        pcall(socket.close, listen_fd)
    end

    local pending = {}
    local active = {}
    for fd, state in pairs(self.active_fds) do
        if state == "pending" then
            pending[#pending + 1] = fd
        elseif state == "starting" or state == "started" then
            active[#active + 1] = fd
        end
    end
    for _, fd in ipairs(pending) do
        if self.active_fds[fd] == "pending" then
            self.active_fds[fd] = nil
            self.active_count = self.active_count - 1
            pcall(socket.close_fd, fd)
        end
    end
    for _, fd in ipairs(active) do
        pcall(socket.shutdown, fd)
    end
end

---接受新连接；超额或关服期间对未 start 的 fd 必须调用 `socket.close_fd` 防止 OS 句柄泄漏。
---@param fd integer
---@param remote_addr string?
function HttpServer:_on_accept(fd, remote_addr)
    local socket = self:_socket()
    if self.closed or self.active_count >= self.max_connections then
        pcall(socket.close_fd, fd)
        return
    end
    self.active_count = self.active_count + 1
    self.active_fds[fd] = "pending"
    local skynet = self:_skynet()
    skynet.fork(function()
        self:_handle_connection(fd, remote_addr)
    end)
end

---@param fd integer
function HttpServer:_release_connection(fd)
    local state = self.active_fds[fd]
    if state == nil then
        return
    end
    self.active_fds[fd] = nil
    self.active_count = self.active_count - 1
    local socket = self:_socket()
    if state == "started" or state == "starting" then
        pcall(socket.close, fd)
    elseif state == "pending" then
        pcall(socket.close_fd, fd)
    end
end

---@param headers table<string, string|string[]>
---@param body string
---@return integer? error_status
---@return string? error_name
function HttpServer:_validate_framing(headers, body)
    local raw_te = headers["transfer-encoding"]
    local raw_cl = headers["content-length"]
    if raw_te ~= nil and raw_cl ~= nil then
        return 400, "bad_request"
    end
    if raw_cl ~= nil then
        -- 重复 Content-Length 会被 http.internal.parseheader 折叠为 table，必须直接拒绝。
        if type(raw_cl) ~= "string" then
            return 400, "bad_request"
        end
        local trimmed = raw_cl:gsub("[ \t]+$", "")
        if not trimmed:match("^%d+$") then
            return 400, "bad_request"
        end
        local length = math.tointeger(trimmed)
        if not length or length < 0 then
            return 400, "bad_request"
        end
        if length > self.max_body_bytes then
            return 413, "payload_too_large"
        end
    end
    if #body > self.max_body_bytes then
        return 413, "payload_too_large"
    end
    return nil, nil
end

---@param code integer?
---@param raw_url any
---@param method string?
---@param headers table<string, string|string[]>?
---@param body string?
---@param remote_addr string?
---@return helper.HttpResponse?
function HttpServer:_dispatch_request(code, raw_url, method, headers, body, remote_addr)
    local sockethelper = self:_sockethelper()
    if not code then
        if raw_url == sockethelper.socket_error then
            return nil
        end
        log.failure(self.log_tag, "read_request", raw_url)
        return self:_json_response(400, { error = "bad_request" })
    end
    if code ~= 200 then
        return self:_json_response(code, { error = STATUS_ERROR_NAMES[code] or "http_error" })
    end

    local safe_headers = type(headers) == "table" and headers or {}
    local safe_body = type(body) == "string" and body or ""
    local frame_status, frame_err = self:_validate_framing(safe_headers, safe_body)
    if frame_status then
        return self:_json_response(frame_status, { error = frame_err })
    end

    if type(raw_url) ~= "string" or type(method) ~= "string" or method == "" then
        return self:_json_response(400, { error = "bad_request" })
    end

    local query_pos = raw_url:find("?", 1, true)
    local path = query_pos and raw_url:sub(1, query_pos - 1) or raw_url
    local raw_query = query_pos and raw_url:sub(query_pos + 1) or ""

    local query, query_err = HttpRouter.parse_query(raw_query)
    if not query then
        return self:_json_response(400, { error = query_err or "invalid_query" })
    end

    local req_method = method:upper()
    ---@type helper.HttpHandler
    local handler_fn
    ---@type table<string, string>
    local params
    if self.router then
        local match_status, detail
        local matched_fn, matched_params
        matched_fn, matched_params, match_status, detail = self.router:match(req_method, path)
        if not matched_fn then
            if match_status == 400 then
                return self:_json_response(400, { error = detail or "invalid_path" })
            end
            if match_status == 405 then
                local allow = type(detail) == "table" and table.concat(detail, ", ") or ""
                return self:_json_response(405, { error = "method_not_allowed" }, { Allow = allow })
            end
            return self:_json_response(404, { error = "not_found" })
        end
        handler_fn = matched_fn
        params = matched_params or {}
    else
        local segments, _, path_err = HttpRouter.decode_path_segments(path)
        if not segments then
            return self:_json_response(400, { error = path_err or "invalid_path" })
        end
        handler_fn = assert(self.handler)
        params = {}
    end

    ---@type helper.HttpRequest
    local req = {
        method = req_method,
        raw_url = raw_url,
        path = path,
        raw_query = raw_query,
        query = query,
        headers = safe_headers,
        body = safe_body,
        params = params,
        remote_addr = remote_addr,
    }

    local ok, first, second, third = xpcall(handler_fn, debug.traceback, req)
    if not ok then
        log.failure(self.log_tag, string.format("%s %s", req_method, path), first)
        return self:_json_response(500, { error = "internal_error" })
    end

    if type(first) == "table" then
        local status = first.status or 200
        if type(status) ~= "number" or status % 1 ~= 0 or status < 100 or status > 599 then
            log.failure(self.log_tag, string.format("%s %s", req_method, path), "无效响应状态码")
            return self:_json_response(500, { error = "internal_error" })
        end
        return {
            status = status,
            headers = first.headers,
            body = first.body,
        }
    end
    if type(first) == "number" and first % 1 == 0 and first >= 100 and first <= 599 then
        return {
            status = first,
            body = second,
            headers = third,
        }
    end
    log.failure(self.log_tag, string.format("%s %s", req_method, path), "处理器返回值类型无效")
    return self:_json_response(500, { error = "internal_error" })
end

---@param writefunc fun(data: string)
---@param response helper.HttpResponse
function HttpServer:_write_response(writefunc, response)
    local out_headers = {}
    if type(response.headers) == "table" then
        for key, value in pairs(response.headers) do
            if type(key) == "string" then
                local lower = key:lower()
                -- httpd.write_response 会自动输出 content-length，且本服务固定短连接关闭。
                if lower ~= "connection" and lower ~= "content-length" then
                    out_headers[key] = value
                end
            end
        end
    end
    out_headers["Connection"] = "close"

    local status = response.status
    local body = response.body
    if body == nil and status ~= 204 and status ~= 304 then
        body = ""
    end

    local httpd = self:_httpd()
    local ok, err = httpd.write_response(writefunc, status, body, out_headers)
    if not ok and err ~= self:_sockethelper().socket_error then
        log.failure(self.log_tag, "write_response", err)
    end
end

---@param fd integer
---@param remote_addr string?
function HttpServer:_handle_connection(fd, remote_addr)
    if self.active_fds[fd] ~= "pending" then
        return
    end
    local guard <close> = setmetatable({ server = self, fd = fd }, connection_guard_mt)
    local _ = guard

    if self.closed then
        return
    end

    local socket = self:_socket()
    -- socket.start 会先登记 socket_pool[fd] 再让出，提前置 starting 防止并发 close 误走 close_fd 或双减计数。
    self.active_fds[fd] = "starting"
    local started = socket.start(fd)
    if not started then
        self.active_fds[fd] = "start_failed"
        return
    end
    self.active_fds[fd] = "started"
    if self.closed then
        return
    end

    local skynet = self:_skynet()
    local read_state <close> = setmetatable({ reading = true, timed_out = false }, read_state_guard_mt)
    if self.read_timeout_sec > 0 then
        local ticks = math.max(1, math.floor(self.read_timeout_sec * 100 + 0.5))
        skynet.timeout(ticks, function()
            if read_state.reading then
                read_state.timed_out = true
                pcall(socket.shutdown, fd)
            end
        end)
    end

    local sockethelper = self:_sockethelper()
    local httpd = self:_httpd()
    local code, raw_url, method, headers, body = httpd.read_request(sockethelper.readfunc(fd), self.max_body_bytes)
    read_state.reading = false
    if read_state.timed_out then
        return
    end

    local response = self:_dispatch_request(code, raw_url, method, headers, body, remote_addr)
    if response then
        self:_write_response(sockethelper.writefunc(fd), response)
    end
end

return HttpServer
