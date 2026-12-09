-- 按 Skynet 配置规则展开 config.path：可由独立脚本通过 dofile 加载，也可命令行输出单个字段。
local M = {}

---@param config_file string
---@return table<string, any>
function M.load(config_file)
    assert(type(config_file) == "string" and config_file ~= "", "缺少配置文件路径")
    local env = {}
    local current = "./"

    local function include(filename)
        local last = current
        local path, name = filename:match("(.*/)(.*)")
        if path then
            current = path:sub(1, 1) == "/" and path or (current .. path)
        else
            name = filename
        end
        local handle <close> = assert(io.open(current .. name, "r"))
        local code = assert(handle:read("a"))
        code = code:gsub("%$([%w_]+)", function(key)
            return assert(os.getenv(key), "os.getenv() failed: " .. key)
        end)
        assert(load(code, "@" .. filename, "t", env))()
        current = last
    end

    setmetatable(env, { __index = { include = include } })
    include(config_file)
    setmetatable(env, nil)
    return env
end

if type(arg) == "table" and type(arg[0]) == "string" and arg[0]:match("export_path%.lua$") then
    local config_file, field = arg[1], arg[2]
    assert(config_file and field, "用法: export_path.lua <配置文件> <字段名>")
    local env = M.load(config_file)
    local value = assert(env[field], "配置缺少字段: " .. field)
    io.write(tostring(value))
end

return M
