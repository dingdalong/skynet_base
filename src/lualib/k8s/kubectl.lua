local agent_fs = require("agent_filesystem")
local agent_process = require("agent_process")
local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local json = require("cjson")
local lfs = require("lfs")
local poll = require("posix.poll")
local time = require("posix.time")
local unistd = require("posix.unistd")

local M = {}

M.KUBECTL_BIN = "/usr/local/bin/kubectl"
M.DEFAULT_TIMEOUT_MS = 60000
M.MAX_OUTPUT_BYTES = 16 * 1024 * 1024

local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function rrot32(x, n)
    return ((x >> n) | (x << (32 - n))) & 0xffffffff
end

---纯 Lua SHA-256（与 sha256sum 输出完全一致），供跨节点对象命名与哈希复用。
---@param msg string
---@return string
function M.sha256_hex(msg)
    assert(type(msg) == "string", "sha256 输入必须是字符串")
    local bitlen = #msg * 8
    local pad_len = (55 - #msg) % 64
    local padded = msg .. "\x80" .. string.rep("\0", pad_len) .. string.pack(">I8", bitlen)

    local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    local w = {}

    for offset = 1, #padded, 64 do
        for i = 1, 16 do
            w[i] = string.unpack(">I4", padded, offset + (i - 1) * 4)
        end
        for i = 17, 64 do
            local s0 = rrot32(w[i - 15], 7) ~ rrot32(w[i - 15], 18) ~ (w[i - 15] >> 3)
            local s1 = rrot32(w[i - 2], 17) ~ rrot32(w[i - 2], 19) ~ (w[i - 2] >> 10)
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff
        end

        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i = 1, 64 do
            local S1 = rrot32(e, 6) ~ rrot32(e, 11) ~ rrot32(e, 25)
            local ch = (e & f) ~ ((~e & 0xffffffff) & g)
            local temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) & 0xffffffff
            local S0 = rrot32(a, 2) ~ rrot32(a, 13) ~ rrot32(a, 22)
            local maj = (a & b) ~ (a & c) ~ (b & c)
            local temp2 = (S0 + maj) & 0xffffffff
            h, g, f = g, f, e
            e = (d + temp1) & 0xffffffff
            d, c, b = c, b, a
            a = (temp1 + temp2) & 0xffffffff
        end

        h0 = (h0 + a) & 0xffffffff
        h1 = (h1 + b) & 0xffffffff
        h2 = (h2 + c) & 0xffffffff
        h3 = (h3 + d) & 0xffffffff
        h4 = (h4 + e) & 0xffffffff
        h5 = (h5 + f) & 0xffffffff
        h6 = (h6 + g) & 0xffffffff
        h7 = (h7 + h) & 0xffffffff
    end

    return string.format("%08x%08x%08x%08x%08x%08x%08x%08x", h0, h1, h2, h3, h4, h5, h6, h7)
end

---@param app_id string
---@return string
function M.app_hash(app_id)
    assert(type(app_id) == "string" and app_id ~= "", "应用 ID 不能为空")
    return M.sha256_hex(app_id):sub(1, 12)
end

local function monotonic_ms()
    local ts = time.clock_gettime(time.CLOCK_MONOTONIC)
    return ts.tv_sec * 1000 + math.floor(ts.tv_nsec / 1000000)
end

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

local function set_nonblocking(fd)
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))
end

local function run_in_skynet(child, skynet, timeout_ms, max_bytes)
    local socket = require("skynet.socket")
    local out_fd, err_fd = child:fds()
    local out_chunks, err_chunks = {}, {}
    local out_bytes, err_bytes = 0, 0
    local readers = 0
    local function attach(fd, chunks, is_out)
        if not fd or fd < 0 then return end
        local ok_bind, id = pcall(socket.bind, fd)
        if not ok_bind or not id then
            pcall(unistd.close, fd)
            return
        end
        readers = readers + 1
        skynet.fork(function()
            pcall(function()
                while true do
                    local data = socket.read(id)
                    if not data then break end
                    if is_out then
                        if out_bytes < max_bytes then
                            local take = math.min(#data, max_bytes - out_bytes)
                            chunks[#chunks + 1] = data:sub(1, take)
                            out_bytes = out_bytes + take
                        end
                    else
                        if err_bytes < max_bytes then
                            local take = math.min(#data, max_bytes - err_bytes)
                            chunks[#chunks + 1] = data:sub(1, take)
                            err_bytes = err_bytes + take
                        end
                    end
                end
            end)
            pcall(socket.close, id)
            pcall(unistd.close, fd)
            readers = readers - 1
        end)
    end
    attach(out_fd, out_chunks, true)
    attach(err_fd, err_chunks, false)

    local timeout_ticks = math.max(1, math.ceil(timeout_ms / 10))
    local deadline = skynet.now() + timeout_ticks
    local status = child:poll()
    while status == nil and skynet.now() < deadline do
        skynet.sleep(1)
        status = child:poll()
    end
    local timed_out = status == nil
    if timed_out then
        child:terminate()
        local reap_deadline = skynet.now() + 50
        while status == nil and skynet.now() < reap_deadline do
            skynet.sleep(1)
            status = child:poll()
        end
    end
    child:close()
    local drain_deadline = skynet.now() + 20
    while readers > 0 and skynet.now() < drain_deadline do
        skynet.sleep(1)
    end
    local stdout = table.concat(out_chunks)
    local stderr = table.concat(err_chunks)
    if timed_out then
        return false, stdout, "command timeout (" .. tostring(timeout_ms) .. "ms): " .. stderr, 124
    end
    return status == 0, stdout, stderr, status
end

local function run_standalone(child, timeout_ms, max_bytes)
    local out_fd, err_fd = child:fds()
    local open_out = out_fd and out_fd >= 0 and out_fd or nil
    local open_err = err_fd and err_fd >= 0 and err_fd or nil
    if open_out then set_nonblocking(open_out) end
    if open_err then set_nonblocking(open_err) end

    local out_chunks, err_chunks = {}, {}
    local out_bytes, err_bytes = 0, 0
    local deadline = monotonic_ms() + timeout_ms
    local timed_out = false
    local status

    local guard <close> = setmetatable({}, {
        __close = function()
            if open_out then
                pcall(unistd.close, open_out); open_out = nil
            end
            if open_err then
                pcall(unistd.close, open_err); open_err = nil
            end
            pcall(child.terminate, child)
            pcall(child.close, child)
        end,
    })

    while true do
        if status == nil then
            status = child:poll()
        end
        if status ~= nil and not open_out and not open_err then
            break
        end
        local remaining = deadline - monotonic_ms()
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
                if open_out and fds[open_out].revents then
                    local rev = fds[open_out].revents
                    if rev.IN or rev.HUP or rev.ERR then
                        local chunk, _, read_code = unistd.read(open_out, 65536)
                        if chunk == "" or (chunk == nil and read_code ~= errno.EINTR and read_code ~= errno.EAGAIN) then
                            unistd.close(open_out)
                            open_out = nil
                        elseif chunk then
                            if out_bytes < max_bytes then
                                local take = math.min(#chunk, max_bytes - out_bytes)
                                out_chunks[#out_chunks + 1] = chunk:sub(1, take)
                                out_bytes = out_bytes + take
                            end
                        end
                    end
                end
                if open_err and fds[open_err].revents then
                    local rev = fds[open_err].revents
                    if rev.IN or rev.HUP or rev.ERR then
                        local chunk, _, read_code = unistd.read(open_err, 65536)
                        if chunk == "" or (chunk == nil and read_code ~= errno.EINTR and read_code ~= errno.EAGAIN) then
                            unistd.close(open_err)
                            open_err = nil
                        elseif chunk then
                            if err_bytes < max_bytes then
                                local take = math.min(#chunk, max_bytes - err_bytes)
                                err_chunks[#err_chunks + 1] = chunk:sub(1, take)
                                err_bytes = err_bytes + take
                            end
                        end
                    end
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
        local reap_deadline = monotonic_ms() + 500
        while status == nil and monotonic_ms() < reap_deadline do
            status = child:poll()
            if status == nil then
                time.nanosleep({ tv_sec = 0, tv_nsec = 10 * 1000000 })
            end
        end
    end
    if open_out then
        pcall(unistd.close, open_out); open_out = nil
    end
    if open_err then
        pcall(unistd.close, open_err); open_err = nil
    end
    child:close()
    -- guard.__close 重复调用 terminate/close 是安全的；避免报错先确保 stdout/stderr 已组装。
    local stdout = table.concat(out_chunks)
    local stderr = table.concat(err_chunks)
    if timed_out then
        return false, stdout, "command timeout (" .. tostring(timeout_ms) .. "ms): " .. stderr, 124
    end
    return status == 0, stdout, stderr, status
end

---通过 process_launcher 非阻塞执行外部二进制。
---@param binary string
---@param args string[]
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.exec_binary(binary, args, opts)
    opts = opts or {}
    local launcher = M.resolve_launcher(opts.launcher)
    local argv = { binary }
    for i = 1, #args do
        local item = args[i]
        assert(type(item) == "string" and not item:find("%z"), "无效命令参数")
        argv[#argv + 1] = item
    end
    local env = M.build_env(opts.env)
    local child = agent_process.spawn(launcher, opts.cwd or ".", argv, env, false)
    local timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
    local max_bytes = opts.max_bytes or M.MAX_OUTPUT_BYTES
    if opts.skynet then
        return run_in_skynet(child, opts.skynet, timeout_ms, max_bytes)
    end
    return run_standalone(child, timeout_ms, max_bytes)
end

---@param args string[]
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.run(args, opts)
    opts = opts or {}
    return M.exec_binary(opts.bin or M.KUBECTL_BIN, args, opts)
end

---将清单写入 0600 临时文件并执行 kubectl apply --server-side。
---@param namespace string?
---@param manifest_text string
---@param opts table?
---@return boolean ok, string stdout, string stderr, integer exit_code
function M.apply(namespace, manifest_text, opts)
    opts = opts or {}
    assert(type(manifest_text) == "string" and #manifest_text > 0, "K8s 清单内容不能为空")
    local temp_path = assert(agent_fs.temporary_file(manifest_text))
    local cleanup <close> = setmetatable({}, {
        __close = function() os.remove(temp_path) end,
    })
    local args = { "apply", "--server-side", "--force-conflicts" }
    if opts.field_manager then
        args[#args + 1] = "--field-manager=" .. opts.field_manager
    end
    if namespace and namespace ~= "" then
        args[#args + 1] = "-n"
        args[#args + 1] = namespace
    end
    args[#args + 1] = "-f"
    args[#args + 1] = temp_path
    return M.run(args, opts)
end

---@param namespace string
---@param resource string
---@param name string?
---@param opts table?
---@return table? decoded, string? err
function M.get_json(namespace, resource, name, opts)
    opts = opts or {}
    local args = { "-n", namespace, "get", resource }
    if name and name ~= "" then
        args[#args + 1] = name
    end
    if opts.selector then
        args[#args + 1] = "-l"
        args[#args + 1] = opts.selector
    end
    args[#args + 1] = "-o"
    args[#args + 1] = "json"
    local ok, stdout, stderr = M.run(args, opts)
    if not ok then
        if stderr:find("NotFound", 1, true) or stderr:find("not found", 1, true) then
            return nil, "not_found"
        end
        return nil, stderr ~= "" and stderr or "kubectl get failed"
    end
    local ok_dec, decoded = pcall(json.decode, stdout)
    if not ok_dec or type(decoded) ~= "table" then
        return nil, "kubectl json decode failed"
    end
    return decoded
end

---@param namespace string
---@param resource string
---@param target string?
---@param opts table?
---@return boolean ok, string stderr
function M.delete(namespace, resource, target, opts)
    opts = opts or {}
    local args = { "-n", namespace, "delete", resource }
    if target and target ~= "" then
        args[#args + 1] = target
    end
    if opts.selector then
        args[#args + 1] = "-l"
        args[#args + 1] = opts.selector
    end
    args[#args + 1] = "--ignore-not-found=true"
    if opts.wait == false then
        args[#args + 1] = "--wait=false"
    end
    if opts.grace_period ~= nil then
        args[#args + 1] = "--grace-period=" .. tostring(opts.grace_period)
    end
    if opts.force then
        args[#args + 1] = "--force"
    end
    local ok, _, stderr = M.run(args, opts)
    return ok, stderr
end

---@param namespace string
---@param resource string
---@param replicas integer
---@param opts table?
---@return boolean ok, string stderr
function M.scale(namespace, resource, replicas, opts)
    opts = opts or {}
    local args = { "-n", namespace, "scale", resource, "--replicas=" .. tostring(replicas) }
    local ok, _, stderr = M.run(args, opts)
    return ok, stderr
end

---启动带 stdin 管道的 kubectl exec -i 流式子进程，供 Sandbox Manager 转发自有帧。
---@param namespace string
---@param pod string
---@param container string
---@param cmd_argv string[]
---@param opts table?
---@return userdata child
function M.spawn_exec(namespace, pod, container, cmd_argv, opts)
    opts = opts or {}
    local launcher = M.resolve_launcher(opts.launcher)
    local argv = {
        opts.bin or M.KUBECTL_BIN,
        "exec",
        "-i",
        "-n",
        namespace,
        pod,
        "-c",
        container,
        "--",
    }
    for i = 1, #cmd_argv do
        argv[#argv + 1] = cmd_argv[i]
    end
    return agent_process.spawn(launcher, opts.cwd or ".", argv, M.build_env(opts.env), true)
end

return M
