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

local cli_args = { ... }
local config_file = nil
local base_src_override = nil
local flat_dirs = {}
local explicit_roots = {}
local index = 1
while index <= #cli_args do
    local token = cli_args[index]
    if token == "--config" then
        config_file = assert(cli_args[index + 1], "--config 缺少配置文件路径")
        index = index + 2
    elseif token == "--base-src" then
        base_src_override = assert(cli_args[index + 1], "--base-src 缺少底座源码路径")
        index = index + 2
    elseif token == "--flat" then
        flat_dirs[#flat_dirs + 1] = assert(cli_args[index + 1], "--flat 缺少目录路径")
        index = index + 2
    else
        explicit_roots[#explicit_roots + 1] = token
        index = index + 1
    end
end

local layers = {}
if #explicit_roots > 0 then
    local base_src_norm = normalize_dir(base_src_override or layer_src(base_dir))
    for _, root in ipairs(explicit_roots) do
        layers[#layers + 1] = { path = root, is_base = (normalize_dir(root) == base_src_norm) }
    end
else
    local cfg_path = config_file or (lfs.symlinkattributes("etc/config", "mode") == "file" and "etc/config" or nil)
    if cfg_path then
        local env = export_path.load(cfg_path)
        local base_norm = normalize_dir(env.base_root or base_dir)
        for entry in (env.layer_roots or ""):gmatch("[^;]+") do
            local src = layer_src(entry)
            if lfs.symlinkattributes(src, "mode") == "directory" then
                layers[#layers + 1] = { path = src, is_base = (normalize_dir(entry) == base_norm) }
            end
        end
        if type(env.extra_lua_path) == "string" and env.extra_lua_path ~= "" then
            local seen_flat = {}
            for _, dir in ipairs(flat_dirs) do
                seen_flat[normalize_dir(dir)] = true
            end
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
    else
        layers = {
            { path = "src",               is_base = false },
            { path = layer_src(base_dir), is_base = true },
        }
    end
end

local owners = {}
for _, layer in ipairs(layers) do
    scan_layer(layer.path, "", layer.is_base, owners)
end
for _, flat_dir in ipairs(flat_dirs) do
    scan_flat_dir(flat_dir, owners)
end
