local skynet = require("skynet")
local skynet_debug = require("skynet.debug")

---@class base.hotfix.Patch
---@field table table
---@field key any
---@field value function

---@class base.hotfix.PlanState
---@field patches base.hotfix.Patch[]
---@field visited table<table, table<table, boolean>>
---@field table_map table<table, table>

local hotfix = {}

---@class base.hotfix.Report
---@field updated string[]
---@field skipped string[]

---@param path string
---@param key any
---@return string
local function field_path(path, key)
    if type(key) == "string" and key:match("^[%a_][%w_]*$") then
        return path .. "." .. key
    end
    return string.format("%s[%s]", path, tostring(key))
end

---@param old_value any
---@param new_value any
---@param path string
local function assert_unchanged(old_value, new_value, path)
    if old_value ~= new_value then
        error(string.format("热更新不能修改数据字段 %s", path), 0)
    end
end

---@param state base.hotfix.PlanState
---@param old_table table
---@param new_table table
---@param path string
local function collect_table_patches(state, old_table, new_table, path)
    if old_table == new_table then
        return
    end

    local by_new_table = state.visited[old_table]
    if by_new_table then
        if by_new_table[new_table] then
            return
        end
    else
        by_new_table = {}
        state.visited[old_table] = by_new_table
    end
    by_new_table[new_table] = true
    if state.table_map[new_table] == nil then
        state.table_map[new_table] = old_table
    end

    -- 热修只修改兼容的 Bug 实现，任何导出结构变化都要求重启。
    for key, old_value in pairs(old_table) do
        local new_value = rawget(new_table, key)
        if new_value == nil then
            error(string.format("热更新不能删除字段 %s", field_path(path, key)), 0)
        end
    end

    for key, new_value in pairs(new_table) do
        local old_value = rawget(old_table, key)
        local path_for_key = field_path(path, key)
        if old_value == nil then
            error(string.format("热更新不能新增字段 %s", path_for_key), 0)
        end

        local new_type = type(new_value)
        if new_type ~= type(old_value) then
            error(string.format("热更新不能修改字段类型 %s", path_for_key), 0)
        end

        if new_type == "function" then
            if new_value ~= old_value then
                state.patches[#state.patches + 1] = {
                    table = old_table,
                    key = key,
                    value = new_value,
                }
            end
        elseif new_type == "table" then
            if new_value ~= old_value then
                collect_table_patches(state, old_value, new_value, path_for_key)
            end
        else
            assert_unchanged(old_value, new_value, path_for_key)
        end
    end

    local old_metatable = debug.getmetatable(old_table)
    local new_metatable = debug.getmetatable(new_table)
    if type(old_metatable) ~= type(new_metatable) then
        error(string.format("热更新不能修改元表类型 %s", path), 0)
    end
    if type(old_metatable) == "table" then
        collect_table_patches(state, old_metatable, new_metatable, path .. "<metatable>")
    end
end

---@param module_name string
---@return table candidate
---@return string source
local function load_candidate(module_name)
    local file_path, search_error = package.searchpath(module_name, package.path)
    if not file_path then
        error(string.format("查找热更新模块 %s 失败: %s", module_name, tostring(search_error)), 0)
    end

    local chunk, load_error = loadfile(file_path, "t")
    if not chunk then
        error(string.format("加载热更新模块 %s 失败: %s", module_name, tostring(load_error)), 0)
    end

    local ok, candidate = pcall(chunk, module_name, file_path)
    if not ok then
        error(string.format("执行热更新模块 %s 失败: %s", module_name, tostring(candidate)), 0)
    end
    if type(candidate) ~= "table" then
        error(string.format("热更新模块 %s 必须返回 table", module_name), 0)
    end
    local info = debug.getinfo(chunk, "S")
    return candidate, (info and info.source) or ("@" .. file_path)
end

---@param fn function
---@param table_map table<table, table>
---@param candidate_sources table<string, boolean>
---@param visited_fns table<function, boolean>
local function rebind_candidate_upvalues(fn, table_map, candidate_sources, visited_fns)
    if visited_fns[fn] then
        return
    end
    local info = debug.getinfo(fn, "S")
    if not info or info.what ~= "Lua" or not candidate_sources[info.source] then
        return
    end
    visited_fns[fn] = true

    local index = 1
    while true do
        local name, value = debug.getupvalue(fn, index)
        if not name then
            break
        end
        if type(value) == "table" then
            local mapped = table_map[value]
            if mapped ~= nil then
                debug.setupvalue(fn, index, mapped)
            end
        elseif type(value) == "function" then
            rebind_candidate_upvalues(value, table_map, candidate_sources, visited_fns)
        end
        index = index + 1
    end
end

local function clear_code_cache()
    -- Skynet 默认按文件名缓存编译结果，必须先清理再读取新文件。
    local ok, codecache = pcall(require, "skynet.codecache")
    if ok then
        codecache.clear()
    end
end

---@param module_name string
---@return string?
function hotfix.non_hotfixable(module_name)
    if module_name == "hotfix" or module_name:match("^hotfix%.") then
        return "hotfix 不能热更新自身，请重启服务"
    end
    if module_name == "preload" or module_name == "helper.hotfix_watch" or module_name:match("^luaext%.") then
        return string.format("%s 属于启动初始化代码，请重启服务", module_name)
    end
    return nil
end

function hotfix.clear_code_cache()
    clear_code_cache()
end

---@param module_names string[]
---@param options { skip_cache_clear: boolean? }?
---@return boolean
---@return string?
---@return { updated: string[], skipped: string[] }?
function hotfix.reload(module_names, options)
    if type(module_names) ~= "table" then
        return false, "热更新模块列表必须是 table"
    end

    local unique_names = {}
    for index, module_name in ipairs(module_names) do
        if type(module_name) ~= "string" or module_name == "" then
            return false, string.format("热更新模块列表第 %d 项必须是非空字符串", index)
        end
        local reason = hotfix.non_hotfixable(module_name)
        if reason then
            return false, reason
        end
        unique_names[module_name] = true
    end

    local ordered_names, skipped = {}, {}
    for module_name in pairs(unique_names) do
        if package.loaded[module_name] ~= nil then
            ordered_names[#ordered_names + 1] = module_name
        else
            skipped[#skipped + 1] = module_name
        end
    end
    table.sort(ordered_names)
    table.sort(skipped)
    if #ordered_names == 0 then
        return true, nil, { updated = {}, skipped = skipped }
    end

    local ok, err = xpcall(function()
        if not (options and options.skip_cache_clear) then
            clear_code_cache()
        end

        ---@type table<string, table>
        local candidates = {}
        ---@type table<string, boolean>
        local candidate_sources = {}
        for _, module_name in ipairs(ordered_names) do
            local candidate, source = load_candidate(module_name)
            candidates[module_name] = candidate
            candidate_sources[source] = true
        end

        local state = {
            patches = {},
            visited = {},
            table_map = {},
        }
        for _, module_name in ipairs(ordered_names) do
            local old_module = package.loaded[module_name]
            if type(old_module) ~= "table" then
                error(string.format("已加载模块 %s 的导出值不是 table", module_name), 0)
            end
            collect_table_patches(state, old_module, candidates[module_name], module_name)
        end

        -- 全部候选校验完成后再回绑候选闭包捕获的新类表/模块表引用并写回，避免连续热修后新实例持有上轮失效类表。
        local visited_fns = {}
        for _, patch in ipairs(state.patches) do
            rebind_candidate_upvalues(patch.value, state.table_map, candidate_sources, visited_fns)
            rawset(patch.table, patch.key, patch.value)
        end
    end, debug.traceback)
    if not ok then
        return false, tostring(err)
    end
    return true, nil, { updated = ordered_names, skipped = skipped }
end

---@param command_name string?
function hotfix.install_debug_command(command_name)
    command_name = command_name or "HOTFIX"

    skynet_debug.reg_debugcmd(command_name, function(...)
        local first, second = ...
        local modules, options
        if type(first) == "table" then
            modules, options = first, second
        else
            modules = { ... }
        end
        local call_ok, reloaded, reload_error, report = pcall(hotfix.reload, modules, options)
        if call_ok and reloaded then
            skynet.ret(skynet.pack(true, nil, report))
            return
        end

        local err = call_ok and reload_error or reloaded
        skynet.ret(skynet.pack(false, tostring(err)))
    end)
end

return hotfix
