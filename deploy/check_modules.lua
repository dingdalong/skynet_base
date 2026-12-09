local source_path = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
local script_dir = source_path:match("^(.*)/[^/]+$") or "."
local base_dir = script_dir:gsub("/deploy$", "")
if base_dir == script_dir then
    base_dir = "."
end
package.path = base_dir .. "/src/lualib/?.lua;" .. base_dir .. "/src/lualib/base/?.lua;" .. package.path
package.cpath = base_dir .. "/luaclib/?.so;" .. package.cpath
local lfs = require("lfs")
local export_path = dofile(base_dir .. "/etc/export_path.lua")

---@param path string
---@return string
local function normalize_dir(path)
    local normalized = path:gsub("/+$", "")
    while normalized:sub(1, 2) == "./" do
        normalized = normalized:sub(3)
    end
    if normalized == "." then
        return ""
    end
    return normalized
end

---@param layer string
---@return string
local function layer_src(layer)
    local norm = normalize_dir(layer)
    return norm == "" and "src" or (norm .. "/src")
end

---@param rel string
---@param is_base boolean
---@return string?
local function module_name(rel, is_base)
    local name = (is_base and rel:match("^lualib/base/(.+)%.lua$"))
        or rel:match("^lualib/(.+)%.lua$")
        or rel:match("^service/([^/]+/.+)%.lua$")
    if not name then
        return nil
    end
    return (name:gsub("/init$", ""):gsub("/", "."))
end

---@param dir string
---@param rel string
---@param is_base boolean
---@param owners table<string, string>
local function scan_layer(dir, rel, is_base, owners)
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local path = dir .. "/" .. entry
            local current = rel .. entry
            local mode = assert(lfs.symlinkattributes(path, "mode"), "无法读取文件属性: " .. path)
            if mode == "directory" then
                scan_layer(path, current .. "/", is_base, owners)
            elseif mode == "file" then
                local mod = module_name(current, is_base)
                if mod then
                    if owners[mod] then
                        error(string.format("模块名冲突 module=%s files=%s,%s", mod, owners[mod], path), 0)
                    end
                    owners[mod] = path
                end
            end
        end
    end
end

---扫描短名目录（如 extra_lua_path 声明的扁平目录），与底座 lualib/base/ 共享短名命名空间。
---@param dir string
---@param owners table<string, string>
local function scan_flat_dir(dir, owners)
    if lfs.symlinkattributes(dir, "mode") ~= "directory" then
        return
    end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local path = dir .. "/" .. entry
            if lfs.symlinkattributes(path, "mode") == "file" then
                local mod = entry:match("^(.+)%.lua$")
                if mod then
                    if owners[mod] then
                        error(string.format("模块名冲突 module=%s files=%s,%s", mod, owners[mod], path), 0)
                    end
                    owners[mod] = path
                end
            end
        end
    end
end

assert(select("#", ...) == 0, "check_modules.lua 不接受命令行参数，请在含 etc/config 的节点目录运行")
assert(lfs.symlinkattributes("etc/config", "mode") == "file", "缺少节点配置文件: etc/config")

local env = export_path.load("etc/config")
local base_norm = normalize_dir(env.base_root or base_dir)
local layers = {}
for entry in (env.layer_roots or ""):gmatch("[^;]+") do
    local src = layer_src(entry)
    if lfs.symlinkattributes(src, "mode") == "directory" then
        layers[#layers + 1] = { path = src, is_base = (normalize_dir(entry) == base_norm) }
    end
end

local flat_dirs = {}
if type(env.extra_lua_path) == "string" and env.extra_lua_path ~= "" then
    local seen_flat = {}
    for pattern in env.extra_lua_path:gmatch("[^;]+") do
        local dir = pattern:match("^(.+)/%?%.lua$")
        if dir then
            local norm = normalize_dir(dir)
            if not seen_flat[norm] then
                seen_flat[norm] = true
                flat_dirs[#flat_dirs + 1] = dir
            end
        end
    end
end

local owners = {}
for _, layer in ipairs(layers) do
    scan_layer(layer.path, "", layer.is_base, owners)
end
for _, flat_dir in ipairs(flat_dirs) do
    scan_flat_dir(flat_dir, owners)
end
