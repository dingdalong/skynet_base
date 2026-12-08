local agent_archive = require("agent_archive")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local unistd = require("posix.unistd")

local M = {}

M.CRANE_BIN = "/usr/local/bin/crane"
M.DEFAULT_TIMEOUT_MS = 45000
M.DEFAULT_MAX_FILES = 2048
M.DEFAULT_MAX_BYTES = 32 * 1024 * 1024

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
    local ok, stdout, stderr = process_runner.exec_binary(opts.bin or M.CRANE_BIN, args, {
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
    return (path:gsub("/+$", ""))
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

local function write_entry_to_file(reader, dest, size)
    local parent = dest:match("^(.*)/[^/]+$")
    if parent then ensure_dir(parent) end
    local file <close> = assert(io.open(dest, "wb"))
    local left = size
    while left > 0 do
        local chunk = reader:read(math.min(65536, left))
        assert(file:write(chunk))
        left = left - #chunk
    end
    assert(file:flush())
end

---流式调用 crane export 并经 libarchive 按白名单仅落盘 /opt/skynet/deploy.json 与 /opt/skynet/client/...
---@param pinned_image string
---@param out_dir string
---@param opts table?
---@return { deploy_json: string?, client_dir: string?, files: integer, bytes: integer }
function M.export_paths(pinned_image, out_dir, opts)
    opts = opts or {}
    assert(type(pinned_image) == "string" and pinned_image:find("@sha256:", 1, true), "导出必须使用 @sha256 锁定镜像")
    assert(type(out_dir) == "string" and out_dir ~= "", "缺少导出目标目录")
    ensure_dir(out_dir)

    local args = base_args("export", opts)
    args[#args + 1] = pinned_image
    args[#args + 1] = "-"

    local timeout_ms = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
    local max_files = opts.max_files or M.DEFAULT_MAX_FILES
    local max_bytes = opts.max_bytes or M.DEFAULT_MAX_BYTES
    local deadline = process_runner.monotonic_ms() + timeout_ms

    local child = process_runner.spawn(opts.bin or M.CRANE_BIN, args, opts)
    local open_out, open_err = child:fds()
    if open_out and open_out < 0 then open_out = nil end
    if open_err and open_err < 0 then open_err = nil end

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
            if child then
                pcall(child.terminate, child)
                pcall(child.close, child)
                child = nil
            end
        end,
    })

    assert(open_out, "crane 导出缺少 stdout 管道")
    local seen = {}
    local stats = { deploy_json = nil, client_dir = nil, files = 0, bytes = 0 }
    local reader_err = ""
    do
        local reader <close> = agent_archive.open_fd(open_out, open_err or -1, timeout_ms)
        while true do
            local path, kind, size = reader:next()
            if not path then break end
            local target_rel, matched = match_allowed_target(path)
            if not matched or kind == "dir" then
                reader:skip()
            elseif kind == "file" then
                assert(not seen[target_rel], "镜像内存在重复路径: " .. target_rel)
                seen[target_rel] = true
                stats.files = stats.files + 1
                stats.bytes = stats.bytes + size
                assert(stats.files <= max_files, "提取文件数量超出上限")
                assert(stats.bytes <= max_bytes, "提取文件总大小超出上限")
                local dest = out_dir .. "/" .. target_rel
                write_entry_to_file(reader, dest, size)
                if target_rel == "deploy.json" then
                    stats.deploy_json = dest
                elseif target_rel:sub(1, 7) == "client/" then
                    stats.client_dir = out_dir .. "/client"
                end
            else
                error("镜像目标路径仅允许普通文件: " .. path)
            end
        end
        reader_err = reader:stderr()
    end

    local proc, out_fd, err_fd = child, open_out, open_err
    child, open_out, open_err = nil, nil, nil
    local status, stderr, timed_out = process_runner.finish_stream(proc, out_fd, err_fd, deadline, reader_err)
    assert(not timed_out, "等待 crane export 退出超时")
    assert(status == 0, "crane export 失败 code=" .. tostring(status) .. ": " .. stderr)
    return stats
end

return M
