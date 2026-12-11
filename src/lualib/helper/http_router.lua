local class = require("class")

---@alias helper.HttpHandler fun(req: helper.HttpRequest): any, any?, any?

---@class helper.HttpRouteSegment
---@field literal string? 静态段字面值
---@field param string? 动态路径参数名（不含前导冒号）

---@class helper.HttpDynamicRoute
---@field method string 大写 HTTP 方法
---@field pattern string 原始路由模板
---@field handler helper.HttpHandler 路由处理函数
---@field segments helper.HttpRouteSegment[] 编译后的路径段

---@class helper.HttpRouter
---@field new fun(self: helper.HttpRouter): helper.HttpRouter
---@field static_routes table<string, table<string, helper.HttpHandler>> 静态路由表（路径 -> 方法 -> 处理函数）
---@field dynamic_routes helper.HttpDynamicRoute[] 动态路由列表（按注册顺序匹配）
local HttpRouter = class()

function HttpRouter:ctor()
    self.static_routes = {}
    self.dynamic_routes = {}
end

---安全解码 URL 百分号转义；遇到非法或截断的 `%` 序列返回 `nil, "invalid_escape"`。
---@param str string
---@param plus_as_space boolean? 仅在解析 query string 时设为 true，路径解码保持 `+` 原义
---@return string?
---@return string?
function HttpRouter.decode_component(str, plus_as_space)
    assert(type(str) == "string", "URL 组件必须是 string")
    local input = plus_as_space and (str:gsub("+", " ")) or str
    local len = #input
    local percent = input:find("%", 1, true)
    if not percent then
        return input
    end

    local parts = {}
    local cursor = 1
    while percent do
        if percent + 2 > len then
            return nil, "invalid_escape"
        end
        local hex = input:sub(percent + 1, percent + 2)
        if not hex:match("^[0-9a-fA-F][0-9a-fA-F]$") then
            return nil, "invalid_escape"
        end
        if percent > cursor then
            parts[#parts + 1] = input:sub(cursor, percent - 1)
        end
        parts[#parts + 1] = string.char(assert(tonumber(hex, 16)))
        cursor = percent + 3
        percent = input:find("%", cursor, true)
    end
    if cursor <= len then
        parts[#parts + 1] = input:sub(cursor)
    end
    return table.concat(parts)
end

---解析原始 query string（不含前导 `?`），重复键聚合为数组，`+` 按表单语义转为空格。
---@param raw_query string?
---@return table<string, string|string[]>?
---@return string?
function HttpRouter.parse_query(raw_query)
    if raw_query == nil or raw_query == "" then
        return {}
    end
    assert(type(raw_query) == "string", "query 必须是 string")

    local result = {}
    local len = #raw_query
    local pos = 1
    while pos <= len do
        local amp = raw_query:find("&", pos, true)
        local pair = amp and raw_query:sub(pos, amp - 1) or raw_query:sub(pos)
        if pair ~= "" then
            local eq = pair:find("=", 1, true)
            local raw_key = eq and pair:sub(1, eq - 1) or pair
            local raw_value = eq and pair:sub(eq + 1) or ""

            local key, key_err = HttpRouter.decode_component(raw_key, true)
            if not key then
                return nil, key_err
            end
            local value, val_err = HttpRouter.decode_component(raw_value, true)
            if not value then
                return nil, val_err
            end

            local existing = result[key]
            if existing == nil then
                result[key] = value
            elseif type(existing) == "table" then
                existing[#existing + 1] = value
            else
                result[key] = { existing, value }
            end
        end
        if not amp then
            break
        end
        pos = amp + 1
    end
    return result
end

---@param path string
---@return string[]
local function split_raw_segments(path)
    if path == "/" then
        return {}
    end
    local segments = {}
    local body = path:sub(2)
    local len = #body
    local pos = 1
    while true do
        local slash = body:find("/", pos, true)
        if not slash then
            segments[#segments + 1] = body:sub(pos)
            break
        end
        segments[#segments + 1] = body:sub(pos, slash - 1)
        pos = slash + 1
        if pos > len then
            segments[#segments + 1] = ""
            break
        end
    end
    return segments
end

---按 `/` 拆分路径后逐段做安全百分号解码，避免 `%2F` 破坏路由分段边界。
---@param path string
---@return string[]? segments
---@return boolean has_encoded_slash
---@return string? err
function HttpRouter.decode_path_segments(path)
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" then
        return nil, false, "invalid_path"
    end
    local raw_segments = split_raw_segments(path)
    local has_encoded_slash = false
    for index = 1, #raw_segments do
        local seg = raw_segments[index]
        if seg:find("%", 1, true) then
            local decoded, err = HttpRouter.decode_component(seg, false)
            if not decoded then
                return nil, false, err
            end
            if decoded:find("/", 1, true) then
                has_encoded_slash = true
            end
            raw_segments[index] = decoded
        end
    end
    return raw_segments, has_encoded_slash, nil
end

---@param route helper.HttpDynamicRoute
---@param segments string[]
---@return table<string, string>?
local function match_dynamic(route, segments)
    local compiled = route.segments
    if #compiled ~= #segments then
        return nil
    end
    local params = {}
    for index = 1, #compiled do
        local spec = compiled[index]
        local actual = segments[index]
        if spec.param then
            if actual == "" then
                return nil
            end
            params[spec.param] = actual
        elseif actual ~= spec.literal then
            return nil
        end
    end
    return params
end

---@param method string
---@param pattern string
---@param handler helper.HttpHandler
---@return helper.HttpRouter
function HttpRouter:add(method, pattern, handler)
    assert(type(method) == "string" and method:match("^[%a][%a%d%-]*$"), "HTTP 方法格式无效")
    assert(type(pattern) == "string" and pattern:sub(1, 1) == "/", "路由路径必须以 / 开头")
    assert(not pattern:find("?", 1, true), "路由路径不能包含查询串")
    assert(type(handler) == "function", "路由处理函数必须是 function")

    local upper_method = method:upper()
    local raw_segments = split_raw_segments(pattern)
    local has_param = false
    for index = 1, #raw_segments do
        if raw_segments[index]:sub(1, 1) == ":" then
            has_param = true
            break
        end
    end

    if not has_param then
        local by_method = self.static_routes[pattern]
        if not by_method then
            by_method = {}
            self.static_routes[pattern] = by_method
        end
        assert(by_method[upper_method] == nil, string.format("重复注册路由 %s %s", upper_method, pattern))
        by_method[upper_method] = handler
        return self
    end

    local compiled = {}
    local seen_params = {}
    for index = 1, #raw_segments do
        local seg = raw_segments[index]
        if seg:sub(1, 1) == ":" then
            local name = seg:sub(2)
            assert(name:match("^[%a_][%w_]*$"), "无效的路径参数名: " .. seg)
            assert(not seen_params[name], "重复的路径参数名: " .. name)
            seen_params[name] = true
            compiled[index] = { param = name }
        else
            compiled[index] = { literal = seg }
        end
    end

    for _, existing in ipairs(self.dynamic_routes) do
        assert(
            not (existing.method == upper_method and existing.pattern == pattern),
            string.format("重复注册路由 %s %s", upper_method, pattern)
        )
    end
    self.dynamic_routes[#self.dynamic_routes + 1] = {
        method = upper_method,
        pattern = pattern,
        handler = handler,
        segments = compiled,
    }
    return self
end

---@param pattern string
---@param handler helper.HttpHandler
---@return helper.HttpRouter
function HttpRouter:get(pattern, handler)
    return self:add("GET", pattern, handler)
end

---@param pattern string
---@param handler helper.HttpHandler
---@return helper.HttpRouter
function HttpRouter:post(pattern, handler)
    return self:add("POST", pattern, handler)
end

---@param pattern string
---@param handler helper.HttpHandler
---@return helper.HttpRouter
function HttpRouter:put(pattern, handler)
    return self:add("PUT", pattern, handler)
end

---@param pattern string
---@param handler helper.HttpHandler
---@return helper.HttpRouter
function HttpRouter:delete(pattern, handler)
    return self:add("DELETE", pattern, handler)
end

---匹配路由。命中返回 `handler, params`；未命中返回 `nil, nil, status, detail`，
---其中 `status` 为 `400`（非法百分号转义）、`404` 或 `405`（`detail` 为排序后的允许方法列表）。
---@param method string
---@param path string
---@return helper.HttpHandler? handler
---@return table<string, string>? params
---@return integer? error_status
---@return string[]|string? detail
function HttpRouter:match(method, path)
    assert(type(method) == "string" and method ~= "", "HTTP 方法必须是非空字符串")
    local upper_method = method:upper()
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" then
        return nil, nil, 404
    end

    local has_percent = path:find("%", 1, true) ~= nil
    local segments
    local static_entry
    if not has_percent then
        static_entry = self.static_routes[path]
        if static_entry and static_entry[upper_method] then
            return static_entry[upper_method], {}
        end
        segments = split_raw_segments(path)
    else
        local has_encoded_slash, err
        segments, has_encoded_slash, err = HttpRouter.decode_path_segments(path)
        if not segments then
            return nil, nil, 400, err
        end
        if not has_encoded_slash then
            local normalized = #segments == 0 and "/" or ("/" .. table.concat(segments, "/"))
            static_entry = self.static_routes[normalized]
            if static_entry and static_entry[upper_method] then
                return static_entry[upper_method], {}
            end
        end
    end

    for _, route in ipairs(self.dynamic_routes) do
        if route.method == upper_method then
            local params = match_dynamic(route, segments)
            if params then
                return route.handler, params
            end
        end
    end

    local allowed_set = {}
    if static_entry then
        for allowed_method in pairs(static_entry) do
            allowed_set[allowed_method] = true
        end
    end
    for _, route in ipairs(self.dynamic_routes) do
        if not allowed_set[route.method] and match_dynamic(route, segments) then
            allowed_set[route.method] = true
        end
    end

    local allowed = {}
    for allowed_method in pairs(allowed_set) do
        allowed[#allowed + 1] = allowed_method
    end
    if #allowed > 0 then
        table.sort(allowed)
        return nil, nil, 405, allowed
    end
    return nil, nil, 404
end

return HttpRouter
