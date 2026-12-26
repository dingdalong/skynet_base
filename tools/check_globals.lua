-- 使用 Lua 5.5 原生 `global <const> *` 只编译不执行，静态拦截全仓 Lua 文件中的隐式写全局操作。
-- 文件清单复用 format_sources.lua --scope all --list0，保持与格式化/格式检查一致的 Git 追踪、忽略与符号链接过滤规则。

local function quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function capture(command)
    local pipe = assert(io.popen(command))
    local result = assert(pipe:read("a"))
    assert(pipe:close(), "命令执行失败: " .. command)
    return result
end

local function canonical_dir(path)
    return capture("cd " .. quote(path) .. " && pwd -P"):gsub("[\r\n]+$", "")
end

local script_dir = arg[0]:match("^(.*)/[^/]+$") or "."
local tools_dir = canonical_dir(script_dir)

local root = nil
local exclude_dirs = {}
local i = 1
while i <= #arg do
    if arg[i] == "--root" then
        i = i + 1
        assert(arg[i] and arg[i] ~= "", "缺少 --root 参数")
        root = canonical_dir(arg[i])
    elseif arg[i] == "--exclude-dir" then
        i = i + 1
        assert(arg[i] and arg[i] ~= "", "缺少 --exclude-dir 参数")
        exclude_dirs[#exclude_dirs + 1] = canonical_dir(arg[i])
    else
        error("未知选项: " .. tostring(arg[i]))
    end
    i = i + 1
end

if not root then
    root = capture("git rev-parse --show-toplevel"):gsub("[\r\n]+$", "")
end

local function is_excluded(path)
    for idx = 1, #exclude_dirs do
        local dir = exclude_dirs[idx]
        if path == dir or path:sub(1, #dir + 1) == dir .. "/" then
            return true
        end
    end
    return false
end

local function read_all(path)
    local file <close> = assert(io.open(path, "rb"))
    return assert(file:read("a"))
end

local function wrap_source(content)
    local src = content
    if src:sub(1, 3) == "\239\187\191" then
        src = src:sub(4)
    end
    -- 若首行为 shebang，替换为同行声明以保持后续行号完全一致；否则在第一行首部直接拼接。
    if src:sub(1, 1) == "#" then
        local nl = src:find("\n", 1, true)
        if nl then
            return "global <const> * ;" .. src:sub(nl)
        end
        return "global <const> * ;"
    end
    return "global <const> * ; " .. src
end

local list_cmd = "lua " .. quote(tools_dir .. "/format_sources.lua")
    .. " --root " .. quote(root) .. " --scope all --list0"
local raw_list = capture(list_cmd)

local scanned = 0
local failed = 0
local root_prefix = root .. "/"

for path in raw_list:gmatch("([^%z]+)%z") do
    if path:match("%.lua$") and not is_excluded(path) then
        scanned = scanned + 1
        local rel = path:sub(1, #root_prefix) == root_prefix and path:sub(#root_prefix + 1) or path
        local ok, err = load(wrap_source(read_all(path)), "@" .. rel, "t")
        if not ok then
            failed = failed + 1
            io.stderr:write(string.format("隐式全局变量或语法检查失败: %s\n", tostring(err)))
        end
    end
end

if failed > 0 then
    io.stderr:write(string.format("全局变量检查失败：共扫描 %d 个 Lua 文件，发现 %d 处违规\n", scanned, failed))
    os.exit(1)
end

print(string.format("全局变量检查通过（共扫描 %d 个 Lua 文件）", scanned))
