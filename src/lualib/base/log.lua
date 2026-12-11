local skynet = require("skynet")

---@enum base.LogLevel
local LEVELS = {
    debug = 10,
    info = 20,
    warn = 30,
    error = 40,
}

---@type table<integer, "debug"|"info"|"warn"|"error">
local LEVEL_NAMES = {
    [10] = "debug",
    [20] = "info",
    [30] = "warn",
    [40] = "error",
}

local module_name = ...
local existing = (type(module_name) == "string" and package.loaded[module_name]) or package.loaded["log"]

---@class base.LogState
---@field level integer
---@field level_name "debug"|"info"|"warn"|"error"
---@field alert_hook (fun(service: string, method: string, err: any))?
---@field in_alert_hook boolean
local state = type(existing) == "table" and type(existing._state) == "table" and existing._state or {
    level = LEVELS.info,
    level_name = "info",
    alert_hook = nil,
    in_alert_hook = false,
}
if state.in_alert_hook == nil then
    state.in_alert_hook = false
end

local ALERT_GUARD_MT = {
    __close = function()
        state.in_alert_hook = false
    end,
}

local Log = {
    LEVELS = LEVELS,
    _state = state,
}

---@param value any
---@return integer
local function count_format_specifiers(value)
    if type(value) ~= "string" then
        return 0
    end
    local stripped = value:gsub("%%%%", "")
    local _, count = stripped:gsub("%%[-+ #0]*%d*%.?%d*[aAcdeEfgGiopsuxXq]", "")
    return count
end

---@param first any
---@param ... any
---@return string
local function concat_args(first, ...)
    local parts = { tostring(first) }
    local count = select("#", ...)
    for i = 1, count do
        parts[i + 1] = tostring((select(i, ...)))
    end
    return table.concat(parts, " ")
end

---@param level integer
---@param level_tag string?
---@param tag any
---@param method_or_fmt any
---@param ... any
local function emit(level, level_tag, tag, method_or_fmt, ...)
    if level < state.level then
        return
    end
    local extra = select("#", ...)
    local body
    if extra == 0 then
        body = tostring(method_or_fmt)
    else
        local formatted
        local spec_count = count_format_specifiers(method_or_fmt)
        if spec_count > 0 and spec_count <= extra then
            local first_extra = ...
            if spec_count == extra or count_format_specifiers(first_extra) == 0 then
                local ok, res = pcall(string.format, method_or_fmt, ...)
                if ok then
                    formatted = res
                end
            end
        end
        if formatted ~= nil then
            body = formatted
        else
            local format = ...
            local message
            if extra > 1 then
                local ok, res = pcall(string.format, format, select(2, ...))
                message = ok and res or concat_args(format, select(2, ...))
            else
                message = tostring(format)
            end
            body = string.format("%s %s", tostring(method_or_fmt), message)
        end
    end
    if level_tag then
        skynet.error(string.format("[%s] [%s] %s", tostring(tag), level_tag, body))
    else
        skynet.error(string.format("[%s] %s", tostring(tag), body))
    end
end

---@param level "debug"|"info"|"warn"|"error"|integer
---@return "debug"|"info"|"warn"|"error"
function Log.set_level(level)
    local value, name
    if type(level) == "string" then
        value = LEVELS[level]
        name = value and level or nil
    elseif type(level) == "number" and level % 1 == 0 then
        name = LEVEL_NAMES[level]
        value = name and LEVELS[name] or nil
    end
    assert(value ~= nil and name ~= nil, "日志级别必须是 debug/info/warn/error 或对应数值: " .. tostring(level))
    state.level = value
    state.level_name = name
    return name
end

---@return "debug"|"info"|"warn"|"error"
function Log.get_level()
    return state.level_name
end

---@param tag string
---@param method_or_fmt string
---@param ... any
function Log.debug(tag, method_or_fmt, ...)
    emit(LEVELS.debug, "DEBUG", tag, method_or_fmt, ...)
end

---@param tag string
---@param method_or_fmt string
---@param ... any
function Log.info(tag, method_or_fmt, ...)
    emit(LEVELS.info, nil, tag, method_or_fmt, ...)
end

---@param tag string
---@param method_or_fmt string
---@param ... any
function Log.warn(tag, method_or_fmt, ...)
    emit(LEVELS.warn, "WARN", tag, method_or_fmt, ...)
end

---@param tag string
---@param method_or_fmt string
---@param ... any
function Log.error(tag, method_or_fmt, ...)
    emit(LEVELS.error, nil, tag, method_or_fmt, ...)
end

---@param hook (fun(service: string, method: string, err: any))?
function Log.set_alert_hook(hook)
    assert(hook == nil or type(hook) == "function", "alert_hook 必须是函数或 nil")
    state.alert_hook = hook
end

---@return (fun(service: string, method: string, err: any))?
function Log.get_alert_hook()
    return state.alert_hook
end

---@param service string
---@param method string
---@param err any
function Log.failure(service, method, err)
    if LEVELS.error < state.level then
        return
    end
    skynet.error(string.format("[%s] %s 失败 error=%s", tostring(service), tostring(method), tostring(err)))
    local hook = state.alert_hook
    if hook ~= nil and not state.in_alert_hook then
        state.in_alert_hook = true
        local _guard <close> = setmetatable({}, ALERT_GUARD_MT)
        local _ = _guard
        local ok, hook_err = pcall(hook, tostring(service), tostring(method), err)
        if not ok then
            skynet.error(string.format("[log] alert_hook 失败 error=%s", tostring(hook_err)))
        end
    end
end

return Log
