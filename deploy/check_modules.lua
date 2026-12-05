local template = "../server_template"
package.path = template .. "/src/lualib/?.lua;" .. template .. "/src/lualib/base/?.lua;" .. package.path
package.cpath = template .. "/luaclib/?.so;" .. package.cpath
local lfs = require("lfs")

local roots = { ... }
if #roots == 0 then
    roots = { "src", template .. "/src" }
end

---@param rel string
---@return string?
local function module_name(rel)
    local name = rel:match("^lualib/base/(.+)%.lua$")
        or rel:match("^lualib/(.+)%.lua$")
        or rel:match("^service/([^/]+/.+)%.lua$")
    if not name then
        return nil
    end
    return (name:gsub("/init$", ""):gsub("/", "."))
end

---@param dir string
---@param rel string
---@param owners table<string, string>
local function scan(dir, rel, owners)
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local path = dir .. "/" .. entry
            local current = rel .. entry
            local mode = assert(lfs.symlinkattributes(path, "mode"), "无法读取文件属性: " .. path)
            if mode == "directory" then
                scan(path, current .. "/", owners)
            elseif mode == "file" then
                local mod = module_name(current)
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

local owners = {}
for _, root in ipairs(roots) do
    scan(root, "", owners)
end
