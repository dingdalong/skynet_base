local class = require("class")
local lfs = require("lfs")
local skynet = require("skynet")
local log = require("log")

local POLL_TICKS = 50
local SETTLE_TICKS = 20

---@class helper.HotfixWatch
---@field new fun(self: helper.HotfixWatch, node: base.Node, roots: (string|string[])?): helper.HotfixWatch
---@field node base.Node
---@field roots string[]
---@field snapshot table<string, string> 文件路径到内容
---@field modules table<string, string> 文件路径到模块名
---@field candidate table<string, string>?
---@field changed_at integer?
---@field pending table<integer, table<string, string>> 模块名到文件路径
---@field closing boolean
---@field running boolean 定时扫描协程是否在运行
---@field applying boolean 是否有一轮热修正在等待各服务响应
---@field last_error string?
local HotfixWatch = class()

---@param root_dir string
---@param path string
---@return string|nil
local function module_name(root_dir, path)
    if path == "lualib/base/hotfix.lua" or path == "lualib/base/preload.lua"
        or path == "lualib/helper/hotfix_watch.lua" or path:match("^lualib/base/hotfix/")
        or path:match("^lualib/luaext/") then
        return nil
    end
    local entry = path:match("^service/([^/]+)/%1%.lua$")
    if entry then
        -- 同目录存在 init.lua 时由 init.lua 承担短名入口，避免与同名子模块冲突。
        if lfs.symlinkattributes(root_dir .. "/service/" .. entry .. "/init.lua", "mode") == "file" then
            return entry .. "." .. entry
        end
        return entry
    end
    local name = path:match("^lualib/base/(.+)%.lua$") or path:match("^lualib/(.+)%.lua$")
        or path:match("^service/([^/]+/.+)%.lua$")
    if name then
        return (name:gsub("/init$", ""):gsub("/", "."))
    end
end

---@param root_dir string
---@param directory string
---@param relative string
---@param snapshot table<string, string>
---@param owners table<string, string>
---@param modules table<string, string>
local function read_directory(root_dir, directory, relative, snapshot, owners, modules)
    for entry in lfs.dir(directory) do
        if entry ~= "." and entry ~= ".." then
            local path = directory .. "/" .. entry
            local name = relative .. entry
            local mode = assert(lfs.symlinkattributes(path, "mode"), "无法读取文件属性: " .. path)
            if mode == "directory" then
                read_directory(root_dir, path, name .. "/", snapshot, owners, modules)
            elseif mode == "file" then
                local mod = module_name(root_dir, name)
                if mod then
                    if owners[mod] then
                        error(string.format("热修模块名冲突 module=%s files=%s,%s", mod, owners[mod], path), 0)
                    end
                    local handle = assert(io.open(path, "rb"))
                    local content, err = handle:read("a")
                    handle:close()
                    owners[mod] = path
                    modules[path] = mod
                    snapshot[path] = assert(content, err)
                end
            end
        end
    end
end

---@param first table<string, string>
---@param second table<string, string>
---@return boolean
local function equal(first, second)
    for path, content in pairs(first) do
        if second[path] ~= content then return false end
    end
    for path in pairs(second) do
        if first[path] == nil then return false end
    end
    return true
end

---@param set table<string, any>
---@return string[]
local function sorted_names(set)
    local names = {}
    for name in pairs(set) do names[#names + 1] = name end
    table.sort(names)
    return names
end

---@return string[]
local function default_roots()
    local template_root = require("etc.cfg").runtime.template_root
    if template_root == "./" then return { "src" } end
    return { "src", template_root .. "src" }
end

---@param node base.Node
---@param roots (string|string[])?
function HotfixWatch:ctor(node, roots)
    self.node = node
    self.candidate = nil
    self.changed_at = nil
    self.last_error = nil
    if type(roots) == "string" then
        self.roots = { roots }
    elseif type(roots) == "table" then
        self.roots = table.copy(roots)
    else
        self.roots = default_roots()
    end
    self.snapshot = {}
    self.modules = {}
    self.pending = {}
    self.closing = false
    self.running = false
    self.applying = false
end

---@return table<string, string>
---@return table<string, string>
function HotfixWatch:_snapshot()
    local snapshot, owners, modules = {}, {}, {}
    for _, root_dir in ipairs(self.roots) do
        read_directory(root_dir, root_dir, "", snapshot, owners, modules)
    end
    return snapshot, modules
end

---@param request_only boolean? 为 true 时只记录源码基线，等待运维请求，不定时扫描
function HotfixWatch:start(request_only)
    assert(not self.running and not self.closing, "热修监听不能重复启动")
    self.snapshot, self.modules = self:_snapshot()
    if request_only then
        log.info("hotfix_watch", "start", "记录源码基线，等待热修请求 roots=%s", table.concat(self.roots, ","))
        return
    end
    self.running = true
    log.info("hotfix_watch", "start", "监听源码 roots=%s poll_ticks=%d settle_ticks=%d",
        table.concat(self.roots, ","), POLL_TICKS, SETTLE_TICKS)
    skynet.fork(function() self:_run() end)
end

---@param modules table<string, string>
---@return boolean ok
---@return string summary
function HotfixWatch:_reload(modules)
    local services = { { name = ".main", address = skynet.self() } }
    for _, service in ipairs(self.node.services) do
        if service.ready and not service.closed then services[#services + 1] = service end
    end
    -- 只向有待更新模块的服务发送；没有新修改时只重试此前失败的服务。
    local targets, candidates = {}, {}
    for _, target in ipairs(services) do
        local pending = self.pending[target.address] or {}
        for name, path in pairs(modules) do pending[name] = path end
        if next(pending) then
            self.pending[target.address] = pending
            targets[#targets + 1] = target
            for name, path in pairs(pending) do candidates[name] = path end
        end
    end
    local errors = {}
    for _, name in ipairs(sorted_names(candidates)) do
        local file = candidates[name]
        local content = self.snapshot[file]
        if content == nil then
            errors[#errors + 1] = "源码不存在 file=" .. file
        else
            -- 只编译当前快照，不执行候选代码，也不经过 Skynet 的 loadfile 缓存。
            local chunk, err = load(content, "@" .. file, "t")
            if not chunk then errors[#errors + 1] = err end
        end
    end
    if #errors > 0 then
        local summary = "预检查失败 errors=" .. table.concat(errors, "; ")
        log.failure("hotfix_watch", "reload", summary)
        return false, summary
    end
    local requests = skynet.request()
    for _, target in ipairs(targets) do
        local pending = self.pending[target.address]
        requests:add(table.pack(target.address, "debug", "HOTFIX", table.unpack(sorted_names(pending))))
    end
    local responses = {}
    for request, response in requests:select(300) do
        responses[request[1]] = response
    end
    local updated = {}
    for _, target in ipairs(targets) do
        local response = responses[target.address]
        local report = response and response[3]
        if target.closed then
            self.pending[target.address] = nil
        elseif response and response[1] == true and type(report) == "table" then
            local pending = self.pending[target.address]
            for _, name in ipairs(report.updated) do
                updated[pending[name]] = true
            end
            self.pending[target.address] = nil
        else
            local err = tostring(response and response[2] or "热修响应失败或超时"):match("^[^\r\n]*")
            errors[#errors + 1] = target.name .. ": " .. err
        end
    end
    local files = table.concat(sorted_names(updated), ",")
    if #errors > 0 then
        local summary = (next(updated) and "部分更新" or "热修失败") .. " files=" .. files
            .. " errors=" .. table.concat(errors, "; ")
        log.failure("hotfix_watch", "reload", summary)
        return false, summary
    end
    if next(updated) then
        log.info("hotfix_watch", "reload", "已更新 files=%s", files)
    end
    return true, "已更新 files=" .. files
end

--- 用新快照替换基线，把有变化的模块交给各服务；新增和删除文件只报告，需要重启生效。
---@param current table<string, string>
---@param current_modules table<string, string>
---@param retry boolean 没有新修改时是否重试此前失败的服务
---@return boolean ok
---@return string summary
function HotfixWatch:_update(current, current_modules, retry)
    local modules, errors = {}, {}
    for path, content in pairs(current) do
        if self.snapshot[path] == nil then
            errors[#errors + 1] = "新增文件需重启生效 path=" .. path
        elseif self.snapshot[path] ~= content then
            modules[current_modules[path]] = path
        end
    end
    for path in pairs(self.snapshot) do
        if current[path] == nil then
            errors[#errors + 1] = "删除文件需重启生效 path=" .. path
        end
    end
    for _, err in ipairs(errors) do log.failure("hotfix_watch", "update", err) end
    self.snapshot = current
    self.modules = current_modules
    self.candidate = nil
    local ok, summary = true, nil
    if next(modules) or (retry and next(self.pending)) then
        -- 分发期间会让出协程；标记保证定时扫描和运维请求不会同时修改待更新列表。
        self.applying = true
        local called, reloaded, result = pcall(self._reload, self, modules)
        self.applying = false
        if called then
            ok, summary = reloaded, result
        else
            ok, summary = false, tostring(reloaded)
            log.failure("hotfix_watch", "reload", summary)
        end
    end
    if #errors > 0 then
        ok = false
        summary = table.concat(errors, "; ") .. (summary and "; " .. summary or "")
    end
    return ok, summary or "源码没有变化"
end

--- 运维请求时立即对比源码并热修，不等待稳定期。
--- 文件内容已在所有服务生效时返回 ok，因此重复请求同一批文件不会重复分发。
--- rejected 表示请求在对比基线前被拒绝，各服务和基线都没有变化；failed 表示基线已更新但未全部生效。
---@param paths string[] 请求热修的文件，使用相对节点工作目录的路径
---@return "ok"|"failed"|"rejected" status
---@return string summary
function HotfixWatch:apply(paths)
    while self.applying and not self.closing do skynet.sleep(1) end
    if self.closing or self.node.closing then return "rejected", "节点正在关闭" end
    local scanned, current, current_modules = pcall(self._snapshot, self)
    if not scanned then
        local summary = tostring(current)
        log.failure("hotfix_watch", "apply", summary)
        return "rejected", summary
    end
    local unsupported = {}
    for _, path in ipairs(paths) do
        if not current_modules[path] then unsupported[#unsupported + 1] = path end
    end
    if #unsupported > 0 then
        local summary = "不支持热修 files=" .. table.concat(unsupported, ",")
        log.failure("hotfix_watch", "apply", summary)
        return "rejected", summary
    end
    local ok, summary = self:_update(current, current_modules, true)
    if not ok then return "failed", summary end
    return "ok", "已生效 files=" .. table.concat(paths, ",")
end

function HotfixWatch:poll()
    if self.closing or self.node.closing or self.applying then return end
    local current, current_modules = self:_snapshot()
    if equal(self.snapshot, current) then
        self.candidate = nil
        return
    end
    if not self.candidate or not equal(self.candidate, current) then
        self.candidate = current
        self.changed_at = skynet.now()
        return
    end
    if skynet.now() - self.changed_at < SETTLE_TICKS then return end
    self:_update(current, current_modules, false)
end

function HotfixWatch:_run()
    while not self.closing and not self.node.closing do
        skynet.sleep(POLL_TICKS, self)
        if not self.closing and not self.node.closing then
            local ok, err = xpcall(function() self:poll() end, debug.traceback)
            if not ok and err ~= self.last_error then log.failure("hotfix_watch", "poll", err) end
            self.last_error = not ok and err or nil
        end
    end
    self.running = false
end

function HotfixWatch:close()
    self.closing = true
    skynet.wakeup(self)
    while self.running or self.applying do skynet.sleep(1) end
end

return HotfixWatch
