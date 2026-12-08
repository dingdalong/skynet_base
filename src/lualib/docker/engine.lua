local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local poll = require("posix.poll").poll
local signal = require("posix.signal")
local socket = require("posix.sys.socket")
local time = require("posix.time")
local unistd = require("posix.unistd")
local json = require("cjson")

local M = { socket = "/var/run/docker.sock", api = "/v1.47" }
local MAX_RESPONSE_BYTES = 16 * 1024 * 1024

pcall(signal.signal, signal.SIGPIPE, signal.SIG_IGN)

local function escape(value)
    return (value:gsub("[^%w._~-]", function(byte) return string.format("%%%02X", byte:byte()) end))
end

local function monotonic()
    local ts = assert(time.clock_gettime(time.CLOCK_MONOTONIC))
    return ts.tv_sec + ts.tv_nsec / 1e9
end

local function remaining_ms(deadline)
    local left = math.floor((deadline - monotonic()) * 1000)
    return left > 0 and left or 0
end

local function decode_chunks(state, data)
    if data and #data > 0 then
        state.buf = state.buf .. data
    end
    while true do
        if state.phase == "size" then
            local line_end = state.buf:find("\r\n", state.pos, true)
            if not line_end then
                if state.pos > 1 then
                    state.buf = state.buf:sub(state.pos)
                    state.pos = 1
                end
                return nil, false
            end
            local line = state.buf:sub(state.pos, line_end - 1)
            local size_str = line:match("^%s*([0-9a-fA-F]+)%s*$")
                or line:match("^%s*([0-9a-fA-F]+)%s*;.*$")
            if not size_str or #size_str > 12 then return nil, true end
            local size = tonumber(size_str, 16)
            if not size or size < 0 or size > MAX_RESPONSE_BYTES then return nil, true end
            state.pos = line_end + 2
            if size == 0 then
                state.phase = "trailer"
            else
                state.need = size
                state.phase = "data"
            end
        elseif state.phase == "data" then
            local need = state.need
            if state.pos + need + 1 > #state.buf then
                if state.pos > 1 then
                    state.buf = state.buf:sub(state.pos)
                    state.pos = 1
                end
                return nil, false
            end
            if state.buf:sub(state.pos + need, state.pos + need + 1) ~= "\r\n" then
                return nil, true
            end
            state.out[#state.out + 1] = state.buf:sub(state.pos, state.pos + need - 1)
            state.pos = state.pos + need + 2
            state.phase = "size"
        else
            local tail = state.buf:sub(state.pos)
            if tail:sub(1, 2) == "\r\n" or tail:find("\r\n\r\n", 1, true) then
                return table.concat(state.out), false
            end
            return nil, false
        end
    end
end

local function parse_headers(head)
    local status_line = head:match("^([^\r\n]+)")
    local status = status_line and tonumber(status_line:match("^HTTP/1%.[01]%s+(%d%d%d)"))
    assert(status, "Docker HTTP 响应头无效")
    local headers = {}
    for line in head:gmatch("\r\n([^\r\n]+)") do
        local name, value = line:match("^([^:]+):%s*(.-)%s*$")
        if name then
            local key = name:lower()
            headers[key] = headers[key] and (headers[key] .. ", " .. value) or value
        end
    end
    return status, headers
end

local function http_request(method, path, payload, timeout_sec)
    local deadline = monotonic() + (timeout_sec or 30)
    local fd, sock_err = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)
    assert(fd, "Docker socket 创建失败: " .. tostring(sock_err))
    local guard <close> = setmetatable({ fd = fd }, {
        __close = function(holder)
            if holder.fd then
                pcall(unistd.close, holder.fd)
                holder.fd = nil
            end
        end,
    })
    assert(fcntl.fcntl(fd, fcntl.F_SETFD, fcntl.FD_CLOEXEC))
    local ok_conn, conn_err = socket.connect(fd, { family = socket.AF_UNIX, path = M.socket })
    assert(ok_conn, "Docker 连接失败: " .. tostring(conn_err))
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))

    local lines = {
        string.format("%s %s%s HTTP/1.1", method, M.api, path),
        "Host: localhost",
        "Connection: close",
    }
    if payload ~= nil then
        lines[#lines + 1] = "Content-Type: application/json"
        lines[#lines + 1] = "Content-Length: " .. tostring(#payload)
    elseif method == "POST" or method == "PUT" then
        lines[#lines + 1] = "Content-Length: 0"
    end
    local request = table.concat(lines, "\r\n") .. "\r\n\r\n" .. (payload or "")

    local offset = 0
    while offset < #request do
        local n, write_err, code = unistd.write(fd, request, #request - offset, offset)
        if n then
            assert(n > 0, "Docker 请求写入失败")
            offset = offset + n
        elseif code == errno.EAGAIN or code == errno.EWOULDBLOCK then
            local wait_ms = remaining_ms(deadline)
            assert(wait_ms > 0, "Docker 请求写入超时")
            local ready, poll_err, poll_code = poll({ [fd] = { events = { OUT = true } } }, wait_ms)
            if not ready and poll_code ~= errno.EINTR then error(poll_err) end
        elseif code ~= errno.EINTR then
            error("Docker 请求写入失败: " .. tostring(write_err))
        end
    end

    local chunks, total = {}, 0
    local status, headers, body_start, content_length, is_chunked, chunk_state
    local eof = false
    while not eof do
        if status then
            if status == 204 or status == 304 or method == "HEAD" then
                return status, ""
            end
            if content_length then
                local body_len = total - body_start + 1
                if body_len >= content_length then
                    local raw = table.concat(chunks)
                    return status, raw:sub(body_start, body_start + content_length - 1)
                end
            end
            if chunk_state then
                local decoded, invalid = decode_chunks(chunk_state, nil)
                assert(not invalid, "Docker 分块响应格式无效")
                if decoded ~= nil then return status, decoded end
            end
        end
        local wait_ms = remaining_ms(deadline)
        if wait_ms <= 0 then return nil, "timeout" end
        local events = { [fd] = { events = { IN = true } } }
        local ready, poll_err, poll_code = poll(events, wait_ms)
        if not ready then
            if poll_code ~= errno.EINTR then error(poll_err) end
        elseif ready == 0 then
            return nil, "timeout"
        else
            local data, read_err, read_code = unistd.read(fd, 65536)
            if data == "" then
                eof = true
            elseif data then
                total = total + #data
                assert(total <= MAX_RESPONSE_BYTES, "Docker 响应体超过上限")
                if not status then
                    chunks[#chunks + 1] = data
                    local combined = table.concat(chunks)
                    chunks = { combined }
                    local sep = combined:find("\r\n\r\n", 1, true)
                    if sep then
                        status, headers = parse_headers(combined:sub(1, sep - 1))
                        body_start = sep + 4
                        local te = headers["transfer-encoding"]
                        is_chunked = te ~= nil and te:lower():find("chunked", 1, true) ~= nil
                        if is_chunked then
                            chunk_state = {
                                phase = "size",
                                buf = combined:sub(body_start),
                                pos = 1,
                                out = {},
                                need = 0,
                            }
                            chunks = {}
                        elseif headers["content-length"] then
                            content_length = assert(math.tointeger(headers["content-length"]),
                                "Docker Content-Length 无效")
                            assert(content_length >= 0, "Docker Content-Length 无效")
                        end
                    else
                        assert(#combined < 65536, "Docker 响应头过长")
                    end
                elseif chunk_state then
                    local decoded, invalid = decode_chunks(chunk_state, data)
                    assert(not invalid, "Docker 分块响应格式无效")
                    if decoded ~= nil then return status, decoded end
                else
                    chunks[#chunks + 1] = data
                end
            elseif read_code ~= errno.EINTR and read_code ~= errno.EAGAIN and read_code ~= errno.EWOULDBLOCK then
                error("Docker 响应读取失败: " .. tostring(read_err))
            end
        end
    end

    assert(status, "Docker 连接在返回响应头前关闭")
    if status == 204 or status == 304 or method == "HEAD" then return status, "" end
    if chunk_state then
        local decoded, invalid = decode_chunks(chunk_state, nil)
        assert(decoded ~= nil and not invalid, "Docker 分块响应不完整")
        return status, decoded
    end
    local raw = table.concat(chunks)
    local body = raw:sub(body_start)
    if content_length then
        assert(#body >= content_length, "Docker 响应体被截断")
        return status, body:sub(1, content_length)
    end
    return status, body
end

function M.request(method, path, body, missing, timeout)
    local payload = body ~= nil and json.encode(body) or nil
    local status, raw = http_request(method, path, payload, timeout or 30)
    assert(status, "Docker 请求超时: " .. method .. " " .. path)
    if missing == true and status == 404 then return nil end
    if missing == "conflict" and status == 409 then return nil, 409 end
    assert(status >= 200 and status < 300 or status == 304,
        string.format("Docker %s %s HTTP %s%s", method, path, tostring(status),
            raw and raw ~= "" and (": " .. raw:sub(1, 256)) or ""))
    if raw and #raw > 0 then return json.decode(raw) end
end

function M.image_id(image)
    return assert(M.request("GET", "/images/" .. escape(image) .. "/json").Id)
end

function M.tag(image, repository, tag)
    M.request("POST", "/images/" .. escape(image) .. "/tag?repo=" .. escape(repository) .. "&tag=" .. escape(tag))
end

function M.inspect(id, missing)
    return M.request("GET", "/containers/" .. escape(id) .. "/json", nil, missing)
end

function M.create(name, spec)
    local path = name and ("/containers/create?name=" .. escape(name)) or "/containers/create"
    return M.request("POST", path, spec, "conflict")
end

function M.matches(actual, expected)
    if type(actual) ~= "table" then return false end
    for k, v in pairs(expected) do
        if actual[k] ~= v then return false end
    end
    return true
end

function M.list(labels)
    local filters = {}
    for k, v in pairs(labels) do filters[#filters + 1] = k .. "=" .. v end
    return M.request("GET", "/containers/json?all=1&filters=" .. escape(json.encode({ label = filters })))
end

function M.start(id)
    M.request("POST", "/containers/" .. escape(id) .. "/start")
end

function M.wait(id, timeout)
    local ok, status, raw = pcall(http_request, "POST", "/containers/" .. escape(id) .. "/wait", nil, timeout or 15)
    if not ok or not status or status < 200 or status >= 300 then return nil end
    local decoded = raw and #raw > 0 and json.decode(raw) or {}
    return decoded.StatusCode
end

function M.archive(id, path, dest, limit)
    local command = require("docker.command")
    local url = "http://localhost" .. M.api .. "/containers/" .. escape(id) .. "/archive?path=" .. escape(path)
    local status = assert(command.run({ "curl", "-q", "--silent", "--show-error", "--noproxy", "*",
        "--max-time", "30", "--max-filesize", tostring(limit), "--output", dest, "--write-out", "%{http_code}",
        "--unix-socket", M.socket, url }), "容器归档读取失败或超出限额")
    if status == "404" and M.inspect(id, true) then return false end
    assert(status == "200", "容器归档读取失败 HTTP " .. status)
    return true
end

function M.remove(id, force, missing, volumes)
    M.request("DELETE", "/containers/" .. escape(id) .. "?force=" .. (force and "1" or "0")
        .. "&v=" .. (volumes and "1" or "0"), nil, missing)
end

function M.ensure_volume(name, labels)
    local existing = M.request("GET", "/volumes/" .. escape(name), nil, true)
    if existing then
        assert(M.matches(existing.Labels, labels), "数据卷名已被其他应用占用: " .. name)
        return existing
    end
    return M.request("POST", "/volumes/create", {
        Name = name,
        Labels = labels,
    })
end

function M.list_volumes(labels)
    local filters = {}
    for k, v in pairs(labels) do filters[#filters + 1] = k .. "=" .. v end
    local res = M.request("GET", "/volumes?filters=" .. escape(json.encode({ label = filters })))
    if type(res) == "table" and type(res.Volumes) == "table" then
        return res.Volumes
    end
    return {}
end

function M.remove_volume(name, force, missing)
    M.request("DELETE", "/volumes/" .. escape(name) .. "?force=" .. (force and "1" or "0"), nil, missing)
end

return M
