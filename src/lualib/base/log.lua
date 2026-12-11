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
local state = type(existing) == "table" and type(existing._state) == "table" and existing._state or {
    level = LEVELS.info,
    level_name = "info",
}

local Log = {
    LEVELS = LEVELS,
    _state = state,
}

---@param value any
---@return boolean
local function has_format_specifier(value)
    return type(value) == "string" and value:find("%%[-+ #0]*%d*%.?%d*[aAcdeEfgGiopsuxXq%%]") ~= nil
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
    elseif has_format_specifier(method_or_fmt) then
        body = string.format(method_or_fmt, ...)
    else
        local format = ...
        local message
        if extra > 1 then
            message = string.format(format, select(2, ...))
        else
            message = tostring(format)
        end
        body = string.format("%s %s", tostring(method_or_fmt), message)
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

---@param service string
---@param method string
---@param err any
function Log.failure(service, method, err)
    if LEVELS.error < state.level then
        return
    end
    skynet.error(string.format("[%s] %s 失败 error=%s", tostring(service), tostring(method), tostring(err)))
end

return Log
