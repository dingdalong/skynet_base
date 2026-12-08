local agent_process = require("agent_process")
local errno = require("posix.errno")
local fcntl = require("posix.fcntl")
local kubectl = require("k8s.kubectl")
local lfs = require("lfs")
local poll = require("posix.poll")
local time = require("posix.time")
local unistd = require("posix.unistd")

local M = {}

M.CRANE_BIN = "/usr/local/bin/crane"
M.DEFAULT_TIMEOUT_MS = 45000
M.DEFAULT_MAX_FILES = 2048
M.DEFAULT_MAX_BYTES = 32 * 1024 * 1024

local function monotonic_ms()
    local ts = time.clock_gettime(time.CLOCK_MONOTONIC)
    return ts.tv_sec * 1000 + math.floor(ts.tv_nsec / 1000000)
end

local function set_nonblocking(fd)
    local flags = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
    assert(fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK))
end

local function ensure_dir(path)
    local current = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        current = (current == "" or current == "/") and (current .. part) or (current .. "/" .. part)
        local mode = lfs.attributes(current, "mode")
        if not mode then
            assert(lfs.mkdir(current))
        elseif mode ~= "directory" then
            error("路径不是目录: " .. current)
        end
    end
end

---剥离镜像引用末尾的 :tag 或 @sha256:...，保留注册表地址中的 :port。
---@param image string
---@return string repo
function M.normalize_repo(image)
    assert(type(image) == "string" and #image > 0 and #image <= 255 and not image:find("%s"), "镜像名称无效")
    local without_digest = image:match("^([^@]+)@sha256:[0-9a-f]+$") or image
    assert(not without_digest:find("@", 1, true), "镜像摘要格式无效")
    local last_slash = without_digest:match("^.*()/") or 0
    local last_colon = without_digest:match("^.*():") or 0
    if last_colon > last_slash then
        local repo = without_digest:sub(1, last_colon - 1)
        assert(repo ~= "", "镜像仓库名无效")
        return repo
    end
    return without_digest
end

local function base_args(subcommand, opts)
    local args = { subcommand }
    if opts.platform and opts.platform ~= "" then
        args[#args + 1] = "--platform"
        args[#args + 1] = opts.platform
    end
    if opts.insecure then
        args[#args + 1] = "--insecure"
    end
    return args
end

---读取镜像在仓库中的不可变 sha256 摘要，并返回 repo@sha256:... 锁定引用。
---@param image string
---@param opts table?
---@return string pinned_ref, string digest
function M.digest(image, opts)
    opts = opts or {}
    local repo = M.normalize_repo(image)
    local args = base_args("digest", opts)
    args[#args + 1] = image
    local ok, stdout, stderr = kubectl.exec_binary(opts.bin or M.CRANE_BIN, args, {
        launcher = opts.launcher,
        env = opts.env,
        timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS,
        skynet = opts.skynet,
    })
    assert(ok, "读取镜像摘要失败: " .. (stderr ~= "" and stderr or image))
    local digest = stdout:gsub("%s+$", "")
    assert(digest:match("^sha256:[0-9a-f]+$") and #digest == 71, "镜像摘要格式无效: " .. digest)
    return repo .. "@" .. digest, digest
end

local function normalize_tar_path(raw)
    local path = raw:gsub("^%./+", ""):gsub("^/+", "")
    while path:find("//", 1, true) do
        path = path:gsub("//", "/")
    end
    path = path:gsub("/+$", "")
    return path
end

local function match_allowed_target(raw_path)
    local path = normalize_tar_path(raw_path)
    if path == "opt/skynet/deploy.json" then
        return "deploy.json", true
    end
    if path == "opt/skynet/client" then
        return nil, false
    end
    local rel = path:match("^opt/skynet/client/(.+)$")
    if not rel then
        return nil, false
    end
    for segment in rel:gmatch("[^/]+") do
        if segment == "." or segment == ".." or segment:find("[%z\r\n]") then
            error("镜像内客户端包路径非法: " .. raw_path)
        end
    end
    return "client/" .. rel, true
end

local function parse_octal(field)
    local cleaned = field:match("^%s*([0-7]+)")
    if not cleaned then return 0 end
    return tonumber(cleaned, 8) or 0
end

local function parse_tar_size(header)
    local first = header:byte(125)
    -- GNU base-256 编码（>8 GiB 大文件）
    if first and (first & 0x80) ~= 0 then
        local size = 0
        for i = 126, 136 do
            size = size * 256 + header:byte(i)
        end
        return size
    end
    return parse_octal(header:sub(125, 136))
end

local function parse_pax(body)
    local attrs = {}
    local pos = 1
    while pos <= #body do
        local space = body:find(" ", pos, true)
        if not space then break end
        local len = tonumber(body:sub(pos, space - 1))
        if not len or len <= 0 or pos + len - 1 > #body then break end
        local rec = body:sub(space + 1, pos + len - 2) -- 去掉末尾 \n
        local eq = rec:find("=", 1, true)
        if eq then
            attrs[rec:sub(1, eq - 1)] = rec:sub(eq + 1)
        end
        pos = pos + len
    end
    return attrs
end

local function is_zero_block(block)
    return block == string.rep("\0", 512)
end

---流式调用 crane export 并按路径白名单仅落盘 /opt/skynet/deploy.json 与 /opt/skynet/client/...
---@param pinned_image string
---@param out_dir string
---@param opts table?
---@return { deploy_json: string?, client_dir: string?, files: integer, bytes: integer }
function M.export_paths(pinned_image, out_dir, opts)
    opts = opts or {}
    assert(type(pinned_image) == "string" and pinned_image:find("@sha256:", 1, true), "导出必须使用 @sha256 锁定镜像")
    assert(type(out_dir) == "string" and out_dir ~= "", "缺少导出目标目录")
    ensure_dir(out_dir)

    local launcher = kubectl.resolve_launcher(opts.launcher)
    local args = base_args("export", opts)
    args[#args + 1] = pinned_image
    args[#args + 1] = "-"
    local argv = { opts.bin or M.CRANE_BIN }
    for i = 1, #args do argv[#argv + 1] = args[i] end

    local timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
    local max_files = opts.max_files or M.DEFAULT_MAX_FILES
    local max_bytes = opts.max_bytes or M.DEFAULT_MAX_BYTES
    local deadline = monotonic_ms() + timeout_ms

    local child = agent_process.spawn(launcher, opts.cwd or ".", argv, kubectl.build_env(opts.env), false)
    local out_fd, err_fd = child:fds()
    local open_out = out_fd and out_fd >= 0 and out_fd or nil
    local open_err = err_fd and err_fd >= 0 and err_fd or nil
    if open_out then set_nonblocking(open_out) end
    if open_err then set_nonblocking(open_err) end

    local err_chunks = {}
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

    local buffer = ""
    local eof = false

    local function pump_stderr()
        if not open_err then return end
        while true do
            local chunk, _, code = unistd.read(open_err, 8192)
            if chunk == "" or (chunk == nil and code ~= errno.EINTR and code ~= errno.EAGAIN) then
                unistd.close(open_err)
                open_err = nil
                return
            elseif chunk then
                if #err_chunks < 64 then err_chunks[#err_chunks + 1] = chunk end
            else
                return
            end
        end
    end

    local function read_more()
        if eof or not open_out then return false end
        while true do
            local remaining = deadline - monotonic_ms()
            if remaining <= 0 then
                error("导出镜像超时 (" .. tostring(timeout_ms) .. "ms)")
            end
            local fds = { [open_out] = { events = { IN = true } } }
            if open_err then fds[open_err] = { events = { IN = true } } end
            local ready, _, poll_code = poll.poll(fds, math.min(remaining, 50))
            if ready and ready > 0 then
                if open_err and fds[open_err] and fds[open_err].revents then
                    local rev = fds[open_err].revents
                    if rev.IN or rev.HUP or rev.ERR then pump_stderr() end
                end
                local rev = fds[open_out].revents
                if rev.IN or rev.HUP or rev.ERR then
                    local chunk, read_err, read_code = unistd.read(open_out, 65536)
                    if chunk == "" then
                        unistd.close(open_out)
                        open_out = nil
                        eof = true
                        return false
                    elseif chunk then
                        buffer = buffer .. chunk
                        return true
                    elseif read_code ~= errno.EINTR and read_code ~= errno.EAGAIN then
                        error("读取 crane 导出流失败: " .. tostring(read_err))
                    end
                end
            elseif not ready and poll_code ~= errno.EINTR then
                error("等待 crane 导出流失败")
            end
        end
    end

    local function read_exact(n)
        while #buffer < n do
            if not read_more() then
                if #buffer == 0 then return nil end
                error("镜像 tar 流提前结束")
            end
        end
        local out = buffer:sub(1, n)
        buffer = buffer:sub(n + 1)
        return out
    end

    local function skip_exact(n)
        local left = n
        while left > 0 do
            if #buffer > 0 then
                local drop = math.min(#buffer, left)
                buffer = buffer:sub(drop + 1)
                left = left - drop
            else
                if not read_more() then
                    error("镜像 tar 流提前结束")
                end
            end
        end
    end

    local function write_stream_to_file(path, size)
        local parent = path:match("^(.*)/[^/]+$")
        if parent then ensure_dir(parent) end
        local file <close> = assert(io.open(path, "wb"))
        local left = size
        while left > 0 do
            if #buffer == 0 then
                if not read_more() then error("镜像 tar 流提前结束") end
            end
            local take = math.min(#buffer, left)
            assert(file:write(buffer:sub(1, take)))
            buffer = buffer:sub(take + 1)
            left = left - take
        end
        assert(file:flush())
    end

    local pax_next, gnu_longname = nil, nil
    local seen = {}
    local stats = { deploy_json = nil, client_dir = nil, files = 0, bytes = 0 }

    while true do
        local header = read_exact(512)
        if not header then break end
        if is_zero_block(header) then
            -- 消费剩余流确保 crane 正常退出
            while read_more() do buffer = "" end
            break
        end
        local raw_name = header:sub(1, 100):match("^[^%z]*") or ""
        local prefix = header:sub(346, 500):match("^[^%z]*") or ""
        local name = prefix ~= "" and (prefix .. "/" .. raw_name) or raw_name
        local typeflag = header:sub(157, 157)
        local size = parse_tar_size(header)
        local pad = (512 - (size % 512)) % 512

        if typeflag == "x" then
            assert(size <= 1024 * 1024, "PAX 扩展头过大")
            local body = size > 0 and assert(read_exact(size)) or ""
            if pad > 0 then skip_exact(pad) end
            pax_next = parse_pax(body)
        elseif typeflag == "g" then
            if size + pad > 0 then skip_exact(size + pad) end
        elseif typeflag == "L" then
            assert(size <= 65536, "GNU 长文件名过大")
            local body = size > 0 and assert(read_exact(size)) or ""
            if pad > 0 then skip_exact(pad) end
            gnu_longname = body:gsub("%z+$", "")
        else
            if gnu_longname then
                name = gnu_longname
                gnu_longname = nil
            end
            if pax_next then
                if pax_next.path then name = pax_next.path end
                if pax_next.size then size = assert(tonumber(pax_next.size), "PAX 文件大小无效") end
                pax_next = nil
                pad = (512 - (size % 512)) % 512
            end

            local target_rel, matched = match_allowed_target(name)
            if matched then
                if typeflag == "5" then
                    if size + pad > 0 then skip_exact(size + pad) end
                elseif typeflag == "0" or typeflag == "\0" then
                    assert(not seen[target_rel], "镜像内存在重复路径: " .. target_rel)
                    seen[target_rel] = true
                    stats.files = stats.files + 1
                    stats.bytes = stats.bytes + size
                    assert(stats.files <= max_files, "提取文件数量超出上限")
                    assert(stats.bytes <= max_bytes, "提取文件总大小超出上限")
                    local dest = out_dir .. "/" .. target_rel
                    write_stream_to_file(dest, size)
                    if pad > 0 then skip_exact(pad) end
                    if target_rel == "deploy.json" then
                        stats.deploy_json = dest
                    elseif target_rel:sub(1, 7) == "client/" then
                        stats.client_dir = out_dir .. "/client"
                    end
                else
                    error("镜像目标路径仅允许普通文件: " .. name)
                end
            else
                if size + pad > 0 then skip_exact(size + pad) end
            end
        end
    end

    while open_err do
        pump_stderr()
        if open_err then
            local remaining = deadline - monotonic_ms()
            if remaining <= 0 then break end
            poll.poll({ [open_err] = { events = { IN = true } } }, math.min(remaining, 25))
        end
    end
    local status = child:poll()
    while status == nil and monotonic_ms() < deadline do
        time.nanosleep({ tv_sec = 0, tv_nsec = 10 * 1000000 })
        status = child:poll()
    end
    if status == nil then
        child:terminate()
        error("等待 crane export 退出超时")
    end
    child:close()
    assert(status == 0, "crane export 失败 code=" .. tostring(status) .. ": " .. table.concat(err_chunks))
    return stats
end

return M
