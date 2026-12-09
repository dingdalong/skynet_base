-- 从指定根目录运行。文件名以 NUL 分隔从 Git 传递到格式检查入口。
local lfs = require("lfs")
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

local function read(path)
    local file <close> = assert(io.open(path, "rb"))
    return assert(file:read("a"))
end

local function source_files(root, scope)
    local found = {}
    local function collect(options, include)
        local names = capture("git -C " .. quote(root) .. " " .. options ..
            " -z -- '*.lua' '*.proto' ':(exclude,glob)3rd/**' ':(exclude,glob)server/*/3rd/**'" ..
            " ':(exclude,glob).agents/skills/**'")
        for name in names:gmatch("([^%z]+)%z") do found[name] = include end
    end
    if scope == "all" then
        collect("ls-files --cached --others --exclude-standard", true)
    else
        collect("diff --relative --cached --name-only --no-renames --diff-filter=AMT", true)
        collect("ls-files --modified --others --exclude-standard", true)
    end
    collect("ls-files --cached --ignored --exclude-per-directory=.gitignore", nil)
    local paths = {}
    for name in pairs(found) do
        local path = root .. "/" .. name
        if lfs.symlinkattributes(path, "mode") == "file" then
            local directory = root
            local linked = false
            for part in name:gmatch("([^/]+)/") do
                directory = directory .. "/" .. part
                if lfs.symlinkattributes(directory, "mode") == "link" then
                    linked = true; break
                end
            end
            if not linked then paths[#paths + 1] = path end
        end
    end
    table.sort(paths)
    return paths
end

local function uri(path)
    return "file://" .. path:gsub("[^%w%-%._~/]", function(byte) return string.format("%%%02X", byte:byte()) end)
end

local function lua_command(root, binary, path, scope)
    local args = { quote(binary), quote(tools_dir .. "/format_lua.lua"), quote(uri(path)), scope }
    local dir = path:match("^(.*)/")
    while true do
        local config = dir .. "/.editorconfig"
        if lfs.attributes(config, "mode") == "file" then
            args[#args + 1] = quote(uri(dir))
            args[#args + 1] = quote(config)
        end
        if dir == root then break end
        dir = dir:match("^(.*)/")
    end
    return table.concat(args, " ")
end

local scope, list, root = "changed", false, nil
local i = 1
while i <= #arg do
    if arg[i] == "--list0" then
        list = true
    elseif arg[i] == "--scope" then
        i = i + 1
        scope = arg[i]
        assert(scope == "all" or scope == "changed", "无效的格式化范围")
    elseif arg[i] == "--root" then
        i = i + 1
        assert(arg[i] and arg[i] ~= "", "缺少 --root 目录")
        root = canonical_dir(arg[i])
    else
        error("未知选项 " .. arg[i])
    end
    i = i + 1
end

if not root then
    root = capture("git rev-parse --show-toplevel"):gsub("[\r\n]+$", "")
end

for _, path in ipairs(source_files(root, scope)) do
    if list then
        io.write(path, "\0")
    else
        local command
        if path:match("%.lua$") then
            command = lua_command(root, "lua-language-server", path, scope)
        else
            local style =
            "{BasedOnStyle: Google, IndentWidth: 2, SortIncludes: Never, LineEnding: LF, InsertNewlineAtEOF: true}"
            command = "clang-format" ..
                " --fail-on-incomplete-format --style=" .. quote(style) .. " --assume-filename=" .. quote(path)
        end
        local formatted = capture(command .. " < " .. quote(path))
        if formatted ~= read(path) then
            local file <close> = assert(io.open(path, "wb"))
            assert(file:write(formatted))
            print("已格式化 " .. path:sub(#root + 2))
        end
    end
end
