-- 按 Skynet 配置规则展开 config.path，为测试运行器输出 lua_path 或 lua_cpath。
local config_file, field = arg[1], arg[2]
assert(config_file and field, "用法: export_path.lua <配置文件> <字段名>")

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
local value = assert(env[field], "配置缺少字段: " .. field)
io.write(value)
