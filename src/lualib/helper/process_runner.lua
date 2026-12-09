local agent_process = require("agent_process")
local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local lfs = require("lfs")
local poll = require("posix.poll")
local time = require("posix.time")
local unistd = require("posix.unistd")

local M = {}

M.DEFAULT_TIMEOUT_MS = 60000
M.MAX_OUTPUT_BYTES = 16 * 1024 * 1024

local PASSTHROUGH_ENV = {
    "PATH",
    "HOME",
    "KUBECONFIG",
    "KUBERNETES_SERVICE_HOST",
    "KUBERNETES_SERVICE_PORT",
    "KUBERNETES_SERVICE_PORT_HTTPS",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "DOCKER_CONFIG",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "no_proxy",
}

---@return integer
function M.monotonic_ms()
    local ts = time.clock_gettime(time.CLOCK_MONOTONIC)
    return ts.tv_sec * 1000 + math.floor(ts.tv_nsec / 1000000)
end

---@param fd integer
function M.set_nonblocking(fd)
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))
end

---@param override string?
---@return string
function M.resolve_launcher(override)
    if override then return override end
    for _, candidate in ipairs({
        "../server_template/bin/process_launcher",
        "./bin/process_launcher",
        "/opt/skynet/server/server_template/bin/process_launcher",
    }) do
        if lfs.attributes(candidate, "mode") == "file" then
            return candidate
        end
    end
    error("找不到 process_launcher")
end

---@param extra table<string, string | boolean>?
---@return string[]
function M.build_env(extra)
    local merged = {
        PATH = os.getenv("PATH") or "/usr/local/bin:/usr/bin:/bin",
        HOME = os.getenv("HOME") or "/tmp",
    }
    for _, key in ipairs(PASSTHROUGH_ENV) do
        local value = os.getenv(key)
        if value ~= nil and value ~= "" then
            merged[key] = value
        end
    end
    if type(extra) == "table" then
        for key, value in pairs(extra) do
            if value == false then
                merged[key] = nil
            else
                merged[key] = tostring(value)
            end
        end
    end
    local keys = {}
    for key in pairs(merged) do keys[#keys + 1] = key end
    table.sort(keys)
    local list = {}
    for _, key in ipairs(keys) do
        list[#list + 1] = key .. "=" .. merged[key]
    end
    return list
end

local function append_bounded(chunks, bytes, max_bytes, data)
    if not chunks or not max_bytes or bytes >= max_bytes then
        return bytes
    end
    local take = math.min(#data, max_bytes - bytes)
    chunks[#chunks + 1] = take == #data and data or data:sub(1, take)
    return bytes + take
end

local function step_fd(fd, revents, chunks, bytes, max_bytes)
    if not revents or not (revents.IN or revents.HUP or revents.ERR) then
        return fd, bytes
    end
    local chunk, _, code = unistd.read(fd, 65536)
    if chunk == "" or (chunk == nil and code ~= errno.EINTR and code ~= errno.EAGAIN) then
        pcall(unistd.close, fd)
        return nil, bytes
    end
    if chunk then
        bytes = append_bounded(chunks, bytes, max_bytes, chunk)
    end
    return fd, bytes
end

local function drain_and_reap(child, out_fd, err_fd, deadline, out_chunks, err_chunks, max_out, max_err)
    local open_out = out_fd and out_fd >= 0 and out_fd or nil
    local open_err = err_fd and err_fd >= 0 and err_fd or nil
    if open_out then M.set_nonblocking(open_out) end
    if open_err then M.set_nonblocking(open_err) end

    local out_bytes, err_bytes = 0, 0
    local timed_out, status = false, nil

    local active_child = child
    local guard <close> = setmetatable({}, {
        __close = function()
            if open_out then
                pcall(unistd.close, open_out)
                open_out = nil
            end
            if open_err then
                pcall(unistd.close, open_err)
                open_err = nil
            end
            if active_child then
                if active_child.terminate then
                    pcall(active_child.terminate, active_child)
                end
                pcall(active_child.close, active_child)
                active_child = nil
            end
        end,
    })

    while true do
        if status == nil then
            status = child:poll()
        end
        if status ~= nil and not open_out and not open_err then
            break
        end
        local remaining = deadline - M.monotonic_ms()
        if remaining <= 0 then
            timed_out = true
            break
        end
        local wait_ms = math.min(remaining, 25)
        if open_out or open_err then
            local fds = {}
            if open_out then fds[open_out] = { events = { IN = true } } end
            if open_err then fds[open_err] = { events = { IN = true } } end
            local ready, _, poll_code = poll.poll(fds, wait_ms)
            if ready and ready > 0 then
                if open_out then
                    open_out, out_bytes = step_fd(open_out, fds[open_out].revents, out_chunks, out_bytes, max_out)
                end
                if open_err then
                    open_err, err_bytes = step_fd(open_err, fds[open_err].revents, err_chunks, err_bytes, max_err)
                end
            elseif not ready and poll_code ~= errno.EINTR then
                break
            end
        else
            time.nanosleep({ tv_sec = 0, tv_nsec = math.min(wait_ms, 20) * 1000000 })
        end
    end

    if timed_out then
        child:terminate()
        local reap_deadline = M.monotonic_ms() + 500
        while status == nil and M.monotonic_ms() < reap_deadline do
            status = child:poll()
            if status == nil then
                time.nanosleep({ tv_sec = 0, tv_nsec = 10 * 1000000 })
            end
        end
    end
    if open_out then
        pcall(unistd.close, open_out)
        open_out = nil
    end
    if open_err then
        pcall(unistd.close, open_err)
        open_err = nil
    end
    active_child = nil
    child:close()
    return status, timed_out
end

local PIPE_READ_BUDGET_BYTES = 1024 * 1024

local function drain_nonblocking_fd(fd, chunks, bytes, max_bytes)
    local read_bytes = 0
    while fd and read_bytes < PIPE_READ_BUDGET_BYTES do
        local chunk, _, code = unistd.read(fd, 65536)
        if chunk == "" then
            pcall(unistd.close, fd)
            return nil, bytes
        elseif chunk then
            read_bytes = read_bytes + #chunk
            bytes = append_bounded(chunks, bytes, max_bytes, chunk)
        elseif code == errno.EAGAIN or code == errno.EWOULDBLOCK then
            return fd, bytes
        elseif code ~= errno.EINTR then
            pcall(unistd.close, fd)
            return nil, bytes
        end
    end
    return fd, bytes
end

local function run_in_skynet(child, skynet, timeout_ms, max_bytes)
    -- 严禁对子进程管道调用 skynet.socket.bind：管道 EOF 会把 SOCKET_TYPE_BIND 改写为
    -- SOCKET_TYPE_HALFCLOSE_READ，导致 force_close 再次 close(fd) 与 unistd.close 双关误杀并发连接。
    local out_fd, err_fd = child:fds()
    local open_out = out_fd and out_fd >= 0 and out_fd or nil
    local open_err = err_fd and err_fd >= 0 and err_fd or nil
    if open_out then M.set_nonblocking(open_out) end
    if open_err then M.set_nonblocking(open_err) end

    local active_child = child
    local guard <close> = setmetatable({}, {
        __close = function()
            if open_out then
                pcall(unistd.close, open_out)
                open_out = nil
            end
            if open_err then
                pcall(unistd.close, open_err)
                open_err = nil
            end
            if active_child then
                if active_child.terminate then
                    pcall(active_child.terminate, active_child)
                end
                pcall(active_child.close, active_child)
                active_child = nil
            end
        end,
    })

    local out_chunks, err_chunks = {}, {}
    local out_bytes, err_bytes = 0, 0
    local deadline = skynet.now() + math.max(1, math.ceil(timeout_ms / 10))
    local status = child:poll()
    while true do
        open_out, out_bytes = drain_nonblocking_fd(open_out, out_chunks, out_bytes, max_bytes)
        open_err, err_bytes = drain_nonblocking_fd(open_err, err_chunks, err_bytes, max_bytes)
        if status == nil then
            status = child:poll()
        end
        if status ~= nil or skynet.now() >= deadline then
            break
        end
        skynet.sleep(1)
    end
    local timed_out = status == nil
    if timed_out then
        if child.terminate then
            child:terminate()
        end
        local reap_deadline = skynet.now() + 50
        while status == nil and skynet.now() < reap_deadline do
            open_out, out_bytes = drain_nonblocking_fd(open_out, out_chunks, out_bytes, max_bytes)
            open_err, err_bytes = drain_nonblocking_fd(open_err, err_chunks, err_bytes, max_bytes)
            skynet.sleep(1)
            status = child:poll()
        end
    end
    local drain_deadline = skynet.now() + 20
    while (open_out or open_err) and skynet.now() < drain_deadline do
        open_out, out_bytes = drain_nonblocking_fd(open_out, out_chunks, out_bytes, max_bytes)
        open_err, err_bytes = drain_nonblocking_fd(open_err, err_chunks, err_bytes, max_bytes)
        if open_out or open_err then
            skynet.sleep(1)
        end
    end
    if open_out then
        pcall(unistd.close, open_out)
        open_out = nil
    end
    if open_err then
        pcall(unistd.close, open_err)
        open_err = nil
    end
    active_child = nil
    child:close()
    local stdout = table.concat(out_chunks)
    local stderr = table.concat(err_chunks)
    if timed_out then
        return false, stdout, "command timeout (" .. tostring(timeout_ms) .. "ms): " .. stderr, 124, true
    end
    return status == 0, stdout, stderr, status, false
end

---通过 process_launcher 启动子进程，供流式管道与一次性命令共用。
---@param binary string
---@param args string[]
---@param opts table?
---@return userdata child
function M.spawn(binary, args, opts)
    opts = opts or {}
    local launcher = M.resolve_launcher(opts.launcher)
    local argv = { binary }
    for i = 1, #args do
        local item = args[i]
        assert(type(item) == "string" and not item:find("%z"), "无效命令参数")
        argv[#argv + 1] = item
    end
    return agent_process.spawn(launcher, opts.cwd or ".", argv, M.build_env(opts.env), opts.with_stdin == true)
end

---通过 process_launcher 非阻塞执行外部二进制。
---@param binary string
---@param args string[]
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code, boolean timed_out
function M.exec_binary(binary, args, opts)
    opts = opts or {}
    local child = M.spawn(binary, args, opts)
    local timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
    local max_bytes = opts.max_bytes or M.MAX_OUTPUT_BYTES
    if opts.skynet then
        return run_in_skynet(child, opts.skynet, timeout_ms, max_bytes)
    end
    local out_fd, err_fd = child:fds()
    local out_chunks, err_chunks = {}, {}
    local status, timed_out = drain_and_reap(
        child,
        out_fd,
        err_fd,
        M.monotonic_ms() + timeout_ms,
        out_chunks,
        err_chunks,
        max_bytes,
        max_bytes
    )
    local stdout = table.concat(out_chunks)
    local stderr = table.concat(err_chunks)
    if timed_out then
        return false, stdout, "command timeout (" .. tostring(timeout_ms) .. "ms): " .. stderr, 124, true
    end
    return status == 0, stdout, stderr, status, false
end

---消费流式子进程残留输出、回收进程并拼合 stderr。
---@param child userdata
---@param out_fd integer?
---@param err_fd integer?
---@param deadline integer
---@param err_prefix string?
---@return integer? status, string stderr, boolean timed_out
function M.finish_stream(child, out_fd, err_fd, deadline, err_prefix)
    local err_chunks = {}
    local status, timed_out = drain_and_reap(child, out_fd, err_fd, deadline, nil, err_chunks, 0, 65536)
    return status, (err_prefix or "") .. table.concat(err_chunks), timed_out
end

return M
