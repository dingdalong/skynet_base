local class = require("class")
local lfs = require("lfs")
local skynet = require("skynet")
local hotfix = require("hotfix")
local log = require("log")

---@class helper.HotfixRoot
---@field path string
---@field is_base boolean

---@class helper.HotfixWatch
---@field new fun(self: helper.HotfixWatch, node: base.Node, roots: (string|string[]|helper.HotfixRoot[])?): helper.HotfixWatch
---@field node base.Node
---@field roots helper.HotfixRoot[]
---@field closing boolean
---@field applying boolean
---@field waiters thread[]?
local HotfixWatch = class()

---@param path string
---@return string
local function normalize_root(path)
    local normalized = path:gsub("/+$", "")
    while normalized:sub(1, 2) == "./" do
        normalized = normalized:sub(3)
    end
    if normalized == "." then
        return ""
    end
    return normalized
end

---@param layer_dir string
---@return string
local function layer_src_path(layer_dir)
    local normalized = normalize_root(layer_dir)
    return normalized == "" and "src" or (normalized .. "/src")
end

---@param map table<string, any>
---@return string[]
local function sorted_keys(map)
    local list = {}
    for key in pairs(map) do
        list[#list + 1] = key
    end
    table.sort(list)
    return list
end

---@return helper.HotfixRoot[]
local function default_roots()
    local config = package.loaded["etc.cfg"]
    local raw_base = (skynet.getenv and skynet.getenv("base_root"))
        or (config and config.runtime and config.runtime.base_root)
        or "./"
    local base_norm = normalize_root(raw_base)
    local raw_layers = skynet.getenv and skynet.getenv("layer_roots")
    if type(raw_layers) == "string" and raw_layers ~= "" then
        local roots = {}
        for entry in raw_layers:gmatch("[^;]+") do
            local norm = normalize_root(entry)
            local src = layer_src_path(entry)
            if lfs.symlinkattributes(src, "mode") == "directory" then
                roots[#roots + 1] = { path = src, is_base = (norm == base_norm) }
            end
        end
        if #roots > 0 then
            return roots
        end
    end
    if base_norm ~= "" then
        local base_src = base_norm .. "/src"
        if lfs.symlinkattributes(base_src, "mode") == "directory" then
            return {
                { path = "src",    is_base = false },
                { path = base_src, is_base = true },
            }
        end
    end
    return { { path = "src", is_base = true } }
end

---@param relative string
---@param is_base boolean
---@return string?
local function module_name(relative, is_base)
    local name = (is_base and relative:match("^lualib/base/(.+)%.lua$"))
        or relative:match("^lualib/(.+)%.lua$")
        or relative:match("^service/([^/]+/.+)%.lua$")
    if not name then
        return nil
    end
    return (name:gsub("/init$", ""):gsub("/", "."))
end

---@param roots helper.HotfixRoot[]
---@param path string
---@return string?
local function resolve_module(roots, path)
    if type(path) ~= "string" or path == "" or path:find("%z") then
        return nil
    end
    local clean_path = normalize_root(path)
    for _, root in ipairs(roots) do
        local prefix = normalize_root(root.path) .. "/"
        if clean_path:sub(1, #prefix) == prefix then
            local relative = clean_path:sub(#prefix + 1)
            if relative ~= "" and not relative:find("..", 1, true) and relative:sub(1, 1) ~= "/"
                and lfs.symlinkattributes(clean_path, "mode") == "file" then
                local mod = module_name(relative, root.is_base)
                if mod and not hotfix.non_hotfixable(mod) then
                    return mod
                end
            end
        end
    end
    return nil
end

---@param node base.Node
---@param roots (string|string[]|helper.HotfixRoot[])?
function HotfixWatch:ctor(node, roots)
    self.node = node
    if type(roots) == "string" then
        self.roots = { { path = normalize_root(roots), is_base = true } }
    elseif type(roots) == "table" then
        self.roots = {}
        for index, entry in ipairs(roots) do
            if type(entry) == "table" then
                self.roots[index] = {
                    path = normalize_root(entry.path),
                    is_base = entry.is_base == true,
                }
            else
                self.roots[index] = {
                    path = normalize_root(entry),
                    is_base = index == #roots,
                }
            end
        end
    else
        self.roots = default_roots()
    end
    self.closing = false
    self.applying = false
    self.waiters = nil
end

---按运维请求的显式文件列表串行执行热修：
---路径映射到模块名 → 全部候选编译预检 → 统一清一次 codecache → 广播 HOTFIX → 汇总结果。
---rejected 表示尚未向任何服务派发；failed 表示派发后存在失败或部分更新。
---@param paths string[]
---@return "ok"|"failed"|"rejected" status
---@return string summary
function HotfixWatch:apply(paths)
    if self.closing or self.node.state ~= "running" or self.node.shutdown_started then
        return "rejected", "节点正在关闭"
    end
    if type(paths) ~= "table" or #paths == 0 then
        local summary = "热修请求缺少文件列表"
        log.failure("hotfix_watch", "apply", summary)
        return "rejected", summary
    end

    local modules, unsupported = {}, {}
    for _, path in ipairs(paths) do
        local mod = resolve_module(self.roots, path)
        if not mod then
            unsupported[#unsupported + 1] = tostring(path)
        elseif modules[mod] and modules[mod] ~= path then
            local summary = string.format("热修模块名冲突 module=%s files=%s,%s", mod, modules[mod], path)
            log.failure("hotfix_watch", "apply", summary)
            return "rejected", summary
        else
            modules[mod] = path
        end
    end
    if #unsupported > 0 then
        local summary = "不支持热修 files=" .. table.concat(unsupported, ",")
        log.failure("hotfix_watch", "apply", summary)
        return "rejected", summary
    end

    local module_list = sorted_keys(modules)
    local errors = {}
    for _, mod in ipairs(module_list) do
        local path = modules[mod]
        local handle, open_err = io.open(path, "rb")
        if not handle then
            errors[#errors + 1] = tostring(open_err)
        else
            local content, read_err = handle:read("a")
            handle:close()
            if not content then
                errors[#errors + 1] = tostring(read_err)
            else
                local chunk, compile_err = load(content, "@" .. path, "t")
                if not chunk then
                    errors[#errors + 1] = compile_err
                end
            end
        end
    end
    if #errors > 0 then
        local summary = "预检查失败 errors=" .. table.concat(errors, "; ")
        log.failure("hotfix_watch", "reload", summary)
        return "rejected", summary
    end

    self.applying = true
    local call_ok, status, summary = pcall(self._broadcast, self, module_list, modules, paths)
    self.applying = false
    if self.waiters then
        local waiters = self.waiters
        self.waiters = nil
        for _, co in ipairs(waiters) do
            skynet.wakeup(co)
        end
    end
    if not call_ok then
        local err = tostring(status)
        log.failure("hotfix_watch", "reload", err)
        return "failed", err
    end
    return status, summary
end

---@param module_list string[]
---@param modules table<string, string>
---@param paths string[]
---@return "ok"|"failed"
---@return string
function HotfixWatch:_broadcast(module_list, modules, paths)
    hotfix.clear_code_cache()
    local targets = { { name = ".main", address = skynet.self() } }
    for _, service in ipairs(self.node.services) do
        if service.ready and not service.closed then
            targets[#targets + 1] = service
        end
    end
    local requests = skynet.request()
    for _, target in ipairs(targets) do
        requests:add(table.pack(target.address, "debug", "HOTFIX", module_list, { skip_cache_clear = true }))
    end
    local responses = {}
    for request, response in requests:select(300) do
        responses[request[1]] = response
    end
    local updated, errors = {}, {}
    for _, target in ipairs(targets) do
        local response = responses[target.address]
        local report = response and response[3]
        if not target.closed then
            if response and response[1] == true and type(report) == "table" then
                for _, mod in ipairs(report.updated) do
                    updated[modules[mod]] = true
                end
            else
                local err = tostring(response and response[2] or "热修响应失败或超时"):match("^[^\r\n]*")
                errors[#errors + 1] = target.name .. ": " .. err
            end
        end
    end
    local files = table.concat(sorted_keys(updated), ",")
    if #errors > 0 then
        local summary = (next(updated) and "部分更新" or "热修失败") .. " files=" .. files
            .. " errors=" .. table.concat(errors, "; ")
        log.failure("hotfix_watch", "reload", summary)
        return "failed", summary
    end
    if next(updated) then
        log.info("hotfix_watch", "reload", "已更新 files=%s", files)
    end
    return "ok", "已生效 files=" .. table.concat(paths, ",")
end

function HotfixWatch:close()
    self.closing = true
    while self.applying do
        self.waiters = self.waiters or {}
        local co = coroutine.running()
        self.waiters[#self.waiters + 1] = co
        skynet.wait(co)
    end
end

return HotfixWatch
