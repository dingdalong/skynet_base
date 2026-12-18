local DEFAULT_RESOLV_CONF = "/etc/resolv.conf"
local DEFAULT_HOSTS = "/etc/hosts"
local DEFAULT_TIMEOUT_TICKS = 3000
local DEFAULT_NDOTS = 1
local MAX_NDOTS = 15
local MAX_DOMAIN_LEN = 253
local MAX_LABEL_LEN = 63
local MAX_RESOLVED_CACHE = 256

---@class helper.DnsResolveOptions
---@field timeout_ticks integer? 总解析超时（厘秒，默认 3000）

---@class helper.DnsConfigureOptions
---@field nameserver string? 上游 DNS 服务器地址（须在首次远端查询前配置，因 `skynet.dns.server` 不会关闭已打开的 UDP 连接）
---@field port integer? 上游 DNS 服务器端口（默认 53）
---@field resolv_conf string? `resolv.conf` 文件路径（默认 `/etc/resolv.conf`）
---@field hosts string? `hosts` 文件路径（默认 `/etc/hosts`）

---@class helper.DnsResolvedEntry
---@field name string 最近一次查成功的完整域名
---@field ipv6 boolean 该结果对应的记录类型（false=A，true=AAAA）

---@class helper.DnsResolvConfig
---@field search string[] 搜索域列表（已去末尾点）
---@field ndots integer glibc ndots 阈值（0..15）

---@class helper.DnsState
---@field nameserver string?
---@field port integer?
---@field resolv_conf string
---@field hosts_path string
---@field hosts_loaded boolean
---@field hosts_table table<string, { ipv4: string?, ipv6: string? }>?
---@field resolv_loaded boolean
---@field resolv_cfg helper.DnsResolvConfig?
---@field resolved_cache table<string, helper.DnsResolvedEntry>
---@field resolved_count integer
---@field skynet_dns table?

local module_name = ...
local existing = (type(module_name) == "string" and package.loaded[module_name]) or package.loaded["helper.dns"]

---@type helper.DnsState
local state = type(existing) == "table" and type(existing._state) == "table" and existing._state
    or {
        nameserver = nil,
        port = nil,
        resolv_conf = DEFAULT_RESOLV_CONF,
        hosts_path = DEFAULT_HOSTS,
        hosts_loaded = false,
        hosts_table = nil,
        resolv_loaded = false,
        resolv_cfg = nil,
        resolved_cache = {},
        resolved_count = 0,
        skynet_dns = nil,
    }

local Dns = {
    _state = state,
}

---@param text string
---@return boolean
local function is_valid_ipv4(text)
    local a, b, c, d = text:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then
        return false
    end
    for _, part in ipairs({ a, b, c, d }) do
        if #part > 3 or (#part > 1 and part:sub(1, 1) == "0") then
            return false
        end
        local num = tonumber(part)
        if not num or num > 255 then
            return false
        end
    end
    return true
end

---@param text string
---@param allow_ipv4_tail boolean
---@return integer?
local function count_ipv6_groups(text, allow_ipv4_tail)
    if text == "" then
        return 0
    end
    if text:sub(1, 1) == ":" or text:sub(-1) == ":" then
        return nil
    end
    local parts = {}
    local start = 1
    while true do
        local sep = text:find(":", start, true)
        if not sep then
            parts[#parts + 1] = text:sub(start)
            break
        end
        parts[#parts + 1] = text:sub(start, sep - 1)
        start = sep + 1
    end
    local groups = 0
    for index = 1, #parts do
        local part = parts[index]
        if part == "" then
            return nil
        end
        if index == #parts and allow_ipv4_tail and part:find(".", 1, true) then
            if not is_valid_ipv4(part) then
                return nil
            end
            groups = groups + 2
        else
            if #part > 4 or not part:match("^[%da-fA-F]+$") then
                return nil
            end
            groups = groups + 1
        end
    end
    return groups
end

---@param text string
---@return boolean
local function is_valid_ipv6(text)
    if not text:find(":", 1, true) or text:find(":::", 1, true) then
        return false
    end
    local double_pos = text:find("::", 1, true)
    if double_pos then
        if text:find("::", double_pos + 2, true) then
            return false
        end
        local left = text:sub(1, double_pos - 1)
        local right = text:sub(double_pos + 2)
        local left_groups = count_ipv6_groups(left, false)
        local right_groups = count_ipv6_groups(right, true)
        if not left_groups or not right_groups then
            return false
        end
        return left_groups + right_groups < 8
    end
    return count_ipv6_groups(text, true) == 8
end

---识别合法 IPv4 / IPv6 字面量；带方括号的 IPv6 返回去掉括号的纯 IP，供 `socket.open(ip, port)` 直接使用。
---@param host string
---@return string?
local function parse_ip_literal(host)
    if host:sub(1, 1) == "[" then
        if host:sub(-1) ~= "]" then
            return nil
        end
        local inner = host:sub(2, -2)
        if is_valid_ipv6(inner) then
            return inner
        end
        return nil
    end
    if is_valid_ipv4(host) or is_valid_ipv6(host) then
        return host
    end
    return nil
end

---校验并规范化主机名（转小写、剥离至多 1 个末尾点），返回规范名与是否原本带末尾点。
---@param raw string
---@return string? clean
---@return boolean has_trailing_dot
local function normalize_hostname(raw)
    local lower = raw:lower()
    if lower == "" or lower == "." then
        return nil, false
    end
    local has_trailing_dot = lower:sub(-1) == "."
    local clean = has_trailing_dot and lower:sub(1, -2) or lower
    if clean == "" or #clean > MAX_DOMAIN_LEN then
        return nil, false
    end
    if clean:sub(1, 1) == "." or clean:sub(-1) == "." or clean:find("..", 1, true) then
        return nil, false
    end
    if not clean:match("^[%l%d_%-%.]+$") then
        return nil, false
    end
    -- 全数字与点组成但未通过 IPv4 校验的值（如 999.999.999.999、1.2.3）不是合法域名。
    if clean:match("^[%d%.]+$") then
        return nil, false
    end
    local start = 1
    while true do
        local dot = clean:find(".", start, true)
        local label = dot and clean:sub(start, dot - 1) or clean:sub(start)
        if #label == 0 or #label > MAX_LABEL_LEN or label:sub(1, 1) == "-" or label:sub(-1) == "-" then
            return nil, false
        end
        if not dot then
            break
        end
        start = dot + 1
    end
    return clean, has_trailing_dot
end

---@return table<string, { ipv4: string?, ipv6: string? }>
local function load_hosts()
    if state.hosts_loaded and state.hosts_table ~= nil then
        return state.hosts_table
    end
    local table_out = {}
    local file <close> = io.open(state.hosts_path, "rb")
    if file then
        for line in file:lines() do
            local body = line:gsub("#.*$", "")
            local tokens = {}
            for token in body:gmatch("%S+") do
                tokens[#tokens + 1] = token
            end
            if #tokens >= 2 then
                local ip = tokens[1]
                local family
                if is_valid_ipv4(ip) then
                    family = "ipv4"
                elseif is_valid_ipv6(ip) then
                    family = "ipv6"
                end
                if family then
                    for index = 2, #tokens do
                        local name = tokens[index]:lower():gsub("%.$", "")
                        if name ~= "" then
                            local entry = table_out[name]
                            if not entry then
                                entry = {}
                                table_out[name] = entry
                            end
                            if not entry[family] then
                                entry[family] = ip
                            end
                        end
                    end
                end
            end
        end
    end
    state.hosts_table = table_out
    state.hosts_loaded = true
    return table_out
end

---@param clean_host string
---@return string?
local function lookup_hosts(clean_host)
    local hosts = load_hosts()
    local entry = hosts[clean_host]
    if not entry then
        return nil
    end
    return entry.ipv4 or entry.ipv6
end

---@return helper.DnsResolvConfig
local function load_resolv_conf()
    if state.resolv_loaded and state.resolv_cfg ~= nil then
        return state.resolv_cfg
    end
    local search = {}
    local ndots = DEFAULT_NDOTS
    local file <close> = io.open(state.resolv_conf, "rb")
    if file then
        for line in file:lines() do
            local body = line:gsub("[#;].*$", "")
            local directive, rest = body:match("^%s*(%S+)%s+(.-)%s*$")
            if directive == "search" then
                search = {}
                for token in rest:gmatch("%S+") do
                    local suffix = normalize_hostname(token)
                    if suffix then
                        search[#search + 1] = suffix
                    end
                end
            elseif directive == "domain" then
                local first = rest:match("^(%S+)")
                local suffix = first and normalize_hostname(first) or nil
                search = suffix and { suffix } or {}
            elseif directive == "options" then
                for token in rest:gmatch("%S+") do
                    local raw_ndots = token:match("^ndots:(%d+)$")
                    if raw_ndots then
                        local parsed = tonumber(raw_ndots)
                        if parsed then
                            ndots = math.min(MAX_NDOTS, math.max(0, math.floor(parsed)))
                        end
                    end
                end
            end
        end
    end
    state.resolv_cfg = {
        search = search,
        ndots = ndots,
    }
    state.resolv_loaded = true
    return state.resolv_cfg
end

---@param clean_host string
---@param has_trailing_dot boolean
---@param resolv helper.DnsResolvConfig
---@return string[]
local function build_candidates(clean_host, has_trailing_dot, resolv)
    if has_trailing_dot or #resolv.search == 0 then
        return { clean_host }
    end
    local _, dot_count = clean_host:gsub("%.", "")
    local candidates = {}
    local seen = {}
    local function add(name)
        if #name <= MAX_DOMAIN_LEN and not seen[name] then
            seen[name] = true
            candidates[#candidates + 1] = name
        end
    end
    local function add_with_search()
        for index = 1, #resolv.search do
            add(clean_host .. "." .. resolv.search[index])
        end
    end
    if dot_count >= resolv.ndots then
        add(clean_host)
        add_with_search()
    else
        add_with_search()
        add(clean_host)
    end
    return candidates
end

---@param raw_key string
---@param resolved_name string
---@param ipv6 boolean
local function remember_resolved(raw_key, resolved_name, ipv6)
    if state.resolved_cache[raw_key] == nil then
        if state.resolved_count >= MAX_RESOLVED_CACHE then
            state.resolved_cache = {}
            state.resolved_count = 0
        end
        state.resolved_count = state.resolved_count + 1
    end
    state.resolved_cache[raw_key] = {
        name = resolved_name,
        ipv6 = ipv6,
    }
end

---@param raw_key string
local function forget_resolved(raw_key)
    if state.resolved_cache[raw_key] ~= nil then
        state.resolved_cache[raw_key] = nil
        state.resolved_count = math.max(0, state.resolved_count - 1)
    end
end

---@return table
local function get_skynet_dns()
    if state.skynet_dns ~= nil then
        return state.skynet_dns
    end
    local skynet_dns = require("skynet.dns")
    -- 关闭 skynet.dns 内置 /etc/hosts 解析（避免绕过本模块 hosts 配置及遗漏关闭文件句柄）。
    skynet_dns.DEFAULT_HOSTS = false
    if state.nameserver ~= nil then
        skynet_dns.server(state.nameserver, state.port)
    end
    state.skynet_dns = skynet_dns
    return skynet_dns
end

---在独立子协程中执行单次 `skynet.dns.resolve` 并受剩余超时约束。
---超时时主动唤醒子协程以立即释放 `request_pool` 请求编号，并丢弃其被提前唤醒时可能返回的过期缓存。
---@param skynet table
---@param skynet_dns table
---@param candidate string
---@param ipv6 boolean
---@param remaining_ticks integer
---@return string? ip
---@return string? err
---@return boolean timed_out
local function query_one(skynet, skynet_dns, candidate, ipv6, remaining_ticks)
    if remaining_ticks <= 0 then
        return nil, "timeout", true
    end
    local parent = coroutine.running()
    local done = false
    local timed_out = false
    local parent_waiting = false
    local result_ip, result_err
    local query_co

    skynet.fork(function()
        if timed_out then
            return
        end
        query_co = coroutine.running()
        local ok, ip, err = pcall(skynet_dns.resolve, candidate, ipv6)
        if timed_out then
            return
        end
        done = true
        if ok and type(ip) == "string" and ip ~= "" then
            result_ip = ip
        elseif not ok then
            result_err = tostring(ip)
        else
            result_err = tostring(err or "no answer")
        end
        if parent_waiting then
            parent_waiting = false
            skynet.wakeup(parent)
        end
    end)

    if not done then
        parent_waiting = true
        skynet.sleep(remaining_ticks)
        parent_waiting = false
    end

    if not done then
        timed_out = true
        if query_co then
            skynet.wakeup(query_co)
        end
        return nil, "timeout", true
    end

    return result_ip, result_err, false
end

---配置 DNS 解析参数（主要用于测试或特殊部署）并清空本地解析缓存。
---注意：`nameserver` 与 `port` 必须在首次远端查询前配置，因底层 `skynet.dns.server()` 不会关闭已打开的 UDP 连接。
---@param opts helper.DnsConfigureOptions?
function Dns.configure(opts)
    assert(opts == nil or type(opts) == "table", "dns.configure 选项必须是 table 或 nil")
    if opts == nil then
        state.nameserver = nil
        state.port = nil
        state.resolv_conf = DEFAULT_RESOLV_CONF
        state.hosts_path = DEFAULT_HOSTS
    else
        if opts.nameserver ~= nil then
            assert(type(opts.nameserver) == "string" and opts.nameserver ~= "", "dns nameserver 必须是非空字符串")
            state.nameserver = opts.nameserver
            state.port = nil
        end
        if opts.port ~= nil then
            assert(
                type(opts.port) == "number" and opts.port % 1 == 0 and opts.port >= 1 and opts.port <= 65535,
                "dns port 必须是 1..65535 的整数"
            )
            state.port = opts.port
        end
        if opts.resolv_conf ~= nil then
            assert(type(opts.resolv_conf) == "string" and opts.resolv_conf ~= "", "dns resolv_conf 必须是非空字符串")
            state.resolv_conf = opts.resolv_conf
        end
        if opts.hosts ~= nil then
            assert(type(opts.hosts) == "string" and opts.hosts ~= "", "dns hosts 必须是非空字符串")
            state.hosts_path = opts.hosts
        end
    end

    state.hosts_loaded = false
    state.hosts_table = nil
    state.resolv_loaded = false
    state.resolv_cfg = nil
    state.resolved_cache = {}
    state.resolved_count = 0

    if state.skynet_dns ~= nil then
        if state.nameserver ~= nil then
            state.skynet_dns.server(state.nameserver, state.port)
        end
        if type(state.skynet_dns.flush) == "function" then
            state.skynet_dns.flush()
        end
    end
end

---异步解析主机名为可直接传给 `socket.open(ip, port)` 的纯 IP 地址，不阻塞 Skynet 网络线程。
---失败时返回 `nil, err`，其中 `err` 包含原始主机名。
---@param host string
---@param opts helper.DnsResolveOptions?
---@return string? ip
---@return string? err
function Dns.resolve(host, opts)
    assert(opts == nil or type(opts) == "table", "dns.resolve 选项必须是 table 或 nil")
    if type(host) ~= "string" or host == "" then
        return nil, "dns invalid host: " .. tostring(host)
    end

    local ip_literal = parse_ip_literal(host)
    if ip_literal then
        return ip_literal, nil
    end

    local clean_host, has_trailing_dot = normalize_hostname(host)
    if not clean_host then
        return nil, "dns invalid host: " .. host
    end

    local hosts_ip = lookup_hosts(clean_host)
    if hosts_ip then
        return hosts_ip, nil
    end

    local timeout_ticks = DEFAULT_TIMEOUT_TICKS
    if opts ~= nil and opts.timeout_ticks ~= nil then
        assert(
            type(opts.timeout_ticks) == "number"
            and opts.timeout_ticks == opts.timeout_ticks
            and opts.timeout_ticks ~= math.huge,
            "dns timeout_ticks 必须是有限数字"
        )
        if opts.timeout_ticks <= 0 then
            return nil, "dns resolve timeout: " .. host
        end
        timeout_ticks = math.max(1, math.ceil(opts.timeout_ticks))
    end

    local skynet = require("skynet")
    local skynet_dns = get_skynet_dns()
    local deadline = skynet.now() + timeout_ticks
    local raw_key = host:lower()
    local last_err

    local skipped_name, skipped_ipv6
    local remembered = state.resolved_cache[raw_key]
    if remembered then
        local remaining = deadline - skynet.now()
        local ip, err, timed_out = query_one(skynet, skynet_dns, remembered.name, remembered.ipv6, remaining)
        if ip then
            return ip, nil
        end
        if timed_out then
            return nil, "dns resolve timeout: " .. host
        end
        last_err = err
        skipped_name, skipped_ipv6 = remembered.name, remembered.ipv6
        forget_resolved(raw_key)
    end

    local resolv = load_resolv_conf()
    local candidates = build_candidates(clean_host, has_trailing_dot, resolv)

    for _, ipv6 in ipairs({ false, true }) do
        for index = 1, #candidates do
            local candidate = candidates[index]
            if not (candidate == skipped_name and ipv6 == skipped_ipv6) then
                local remaining = deadline - skynet.now()
                if remaining <= 0 then
                    return nil, "dns resolve timeout: " .. host
                end
                local ip, err, timed_out = query_one(skynet, skynet_dns, candidate, ipv6, remaining)
                if ip then
                    remember_resolved(raw_key, candidate, ipv6)
                    return ip, nil
                end
                if timed_out then
                    return nil, "dns resolve timeout: " .. host
                end
                last_err = err
            end
        end
    end

    return nil, string.format("dns resolve failed for %s: %s", host, tostring(last_err or "no answer"))
end

return Dns
