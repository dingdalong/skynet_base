-- 使用底座自带 bin/lua + luaposix 请求本机 HTTP 健康端点，供容器 healthcheck 使用。
-- 用法: bin/lua deploy/healthcheck.lua <port> [path] [timeout_sec]

local script_dir = arg[0]:match("^(.*)/[^/]+$") or "."
local base_dir = script_dir:match("^(.*)/deploy$") or (script_dir .. "/..")
package.cpath = base_dir .. "/luaclib/?.so;" .. package.cpath

local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local errno = require("posix.errno")
local ptime = require("posix.time")

local HOST = "127.0.0.1"
local DEFAULT_PATH = "/healthz"
local DEFAULT_TIMEOUT_SEC = 3
local MAX_RESPONSE_BYTES = 65536

---@param msg string
local function fail(msg)
    io.stderr:write("healthcheck failed: " .. msg .. "\n")
    os.exit(1, true)
end

---@return number
local function monotonic_now()
    local ts = ptime.clock_gettime(ptime.CLOCK_MONOTONIC)
    return ts.tv_sec + ts.tv_nsec / 1e9
end

---@param raw any
---@return integer
local function parse_port(raw)
    if type(raw) ~= "string" or not raw:match("^%d+$") then
        fail("用法: healthcheck.lua <port> [path] [timeout_sec]")
    end
    local port = math.tointeger(raw)
    if port == nil or port < 1 or port > 65535 then
        fail("无效端口: " .. tostring(raw))
    end
    return port
end

---@param raw any
---@return string
local function parse_path(raw)
    if raw == nil or raw == "" then
        return DEFAULT_PATH
    end
    if type(raw) ~= "string" or raw:sub(1, 1) ~= "/" or raw:find("[%s%c]") then
        fail("无效路径: " .. tostring(raw))
    end
    return raw
end

---@param raw any
---@return number
local function parse_timeout(raw)
    if raw == nil or raw == "" then
        return DEFAULT_TIMEOUT_SEC
    end
    local sec = tonumber(raw)
    if sec == nil or sec ~= sec or sec <= 0 or sec == math.huge then
        fail("无效超时秒数: " .. tostring(raw))
    end
    return sec
end

---@param fd integer
---@param remaining number
---@return boolean
---@return string?
local function set_socket_timeout(fd, remaining)
    if remaining <= 0 then
        return false, "timeout"
    end
    local sec = math.floor(remaining)
    local usec = math.floor((remaining - sec) * 1e6)
    if sec == 0 and usec < 1000 then
        usec = 1000
    end
    local ok_snd, err_snd = socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_SNDTIMEO, sec, usec)
    if not ok_snd then
        return false, tostring(err_snd)
    end
    local ok_rcv, err_rcv = socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_RCVTIMEO, sec, usec)
    if not ok_rcv then
        return false, tostring(err_rcv)
    end
    return true, nil
end

local port = parse_port(arg[1])
local path = parse_path(arg[2])
local timeout_sec = parse_timeout(arg[3])
local deadline = monotonic_now() + timeout_sec

local fd, sock_err = socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0)
if not fd then
    fail("socket error: " .. tostring(sock_err))
end

local _fd_guard <close> = setmetatable({ fd = fd }, {
    __close = function(guard)
        if guard.fd ~= nil then
            unistd.close(guard.fd)
            guard.fd = nil
        end
    end,
})
local _ = _fd_guard

local ok_to, err_to = set_socket_timeout(fd, deadline - monotonic_now())
if not ok_to then
    fail("setsockopt error: " .. tostring(err_to))
end

local ok_conn, conn_err, conn_errno = socket.connect(fd, {
    family = socket.AF_INET,
    addr = HOST,
    port = port,
})
if not ok_conn then
    fail(string.format("connect %s:%d error: %s (%s)", HOST, port, tostring(conn_err), tostring(conn_errno)))
end

local request = string.format("GET %s HTTP/1.1\r\nHost: %s:%d\r\nConnection: close\r\n\r\n", path, HOST, port)
local sent = 0
while sent < #request do
    local rem = deadline - monotonic_now()
    local ok_t, err_t = set_socket_timeout(fd, rem)
    if not ok_t then
        fail("send timeout: " .. tostring(err_t))
    end
    local n, send_err, send_errno = socket.send(fd, request:sub(sent + 1))
    if not n then
        if send_errno == errno.EINTR then
            -- retry until deadline
        else
            fail("send error: " .. tostring(send_err))
        end
    elseif n == 0 then
        fail("connection closed during send")
    else
        sent = sent + n
    end
end

local chunks = {}
local total = 0
while total < MAX_RESPONSE_BYTES do
    local rem = deadline - monotonic_now()
    local ok_t, err_t = set_socket_timeout(fd, rem)
    if not ok_t then
        fail("recv timeout: " .. tostring(err_t))
    end
    local chunk, recv_err, recv_errno = socket.recv(fd, 4096)
    if not chunk then
        if recv_errno == errno.EINTR then
            -- retry until deadline
        else
            fail("recv error: " .. tostring(recv_err))
        end
    elseif chunk == "" then
        break
    else
        chunks[#chunks + 1] = chunk
        total = total + #chunk
    end
end

local response = table.concat(chunks)
local status_line = response:match("^([^\r\n]+)")
if not status_line then
    fail("empty HTTP response")
end
local code_str = status_line:match("^HTTP/1%.[01] (%d%d%d)")
local status_code = code_str and math.tointeger(code_str) or nil
if status_code == nil then
    fail("invalid HTTP status line: " .. status_line)
end
if status_code < 200 or status_code >= 300 then
    fail(string.format("unhealthy status %d on %s:%d%s", status_code, HOST, port, path))
end

os.exit(0, true)
