local skynet = require("skynet")
local cluster = require("skynet.cluster")
local base_rpc = require("rpc")
local base_error = require("base_error")
local log = require("log")

local DEFAULT_TIMEOUT_TICKS = 300
local clusterd_addr = nil

-- 共享元表守卫：保证每条并行扇出协程退出时递减计数并在归零时唤醒等待协程。
local fork_wait_guard_mt = {
    __close = function(guard)
        local state = guard.state
        state.active = state.active - 1
        if state.active == 0 and state.waiter ~= nil then
            local waiter = state.waiter
            state.waiter = nil
            skynet.wakeup(waiter)
        end
    end,
}

local modname = ...
local existing = type(modname) == "string" and package.loaded[modname] or nil

---@class network.RpcTarget
---@field node string 远端集群节点名
---@field service string|integer 远端服务名（通常以 `@` 开头）或句柄地址

---@alias network.RpcAddress string|integer|network.RpcTarget

---@class network.RpcSelectResult
---@field code base_error 调用或框架返回码
---@field value any? 首个业务返回值（`code == base_error.succ` 时有效）
---@field values table? 完整业务返回值打包表（含 `.n`，保留 `nil` 与 `false`）

---@class network.Rpc
---@field _proxies table<string, integer> 远端 cluster.proxy 句柄缓存（热更新保活）
local Rpc = {}
-- 热更新时复用已有代理缓存表引用，既保留缓存又满足 hotfix.reload 对数据表引用的不变校验。
Rpc._proxies = (type(existing) == "table" and type(existing._proxies) == "table") and existing._proxies or {}

---@param service any
---@return boolean
local function is_valid_service_addr(service)
    return (type(service) == "string" and service ~= "")
        or (type(service) == "number" and service % 1 == 0 and service > 0)
end

---@param target any
---@return boolean is_remote
local function validate_target(target)
    if is_valid_service_addr(target) then
        return false
    end
    if type(target) == "table" then
        assert(type(target.node) == "string" and target.node ~= "", "远端 RPC 目标 node 必须是非空字符串")
        assert(is_valid_service_addr(target.service), "远端 RPC 目标 service 必须是非空字符串或正整数地址")
        return true
    end
    error("无效的 RPC 目标，必须是本地地址或 { node, service }")
end

---@param node string
---@param service string|integer
---@return string
local function proxy_key(node, service)
    return node .. "\0" .. tostring(service)
end

---@return integer?
local function current_ticks()
    if type(skynet.now) == "function" then
        return skynet.now()
    end
    return nil
end

---@param started_at integer?
---@return integer
local function compute_elapsed_ticks(started_at)
    if started_at == nil then
        return 0
    end
    local now = current_ticks()
    if now == nil or now <= started_at then
        return 0
    end
    local diff = math.floor(now - started_at)
    return diff > 0 and diff or 0
end

---@return integer|string?
local function get_clusterd()
    if clusterd_addr ~= nil then
        return clusterd_addr
    end
    if type(skynet.queryservice) ~= "function" then
        return nil
    end
    local ok, addr = pcall(skynet.queryservice, "clusterd")
    if ok and is_valid_service_addr(addr) then
        clusterd_addr = addr
        return addr
    end
    return nil
end

---@param target { node: string, service: string|integer }
---@return integer|string? proxy
---@return base_error? err_code
local function resolve_remote_via_cluster_proxy(target)
    local key = proxy_key(target.node, target.service)
    local cached = Rpc._proxies[key]
    if cached ~= nil then
        return cached, nil
    end
    local ok, proxy = pcall(cluster.proxy, target.node, target.service)
    if not ok or not is_valid_service_addr(proxy) then
        log.failure(
            "network.rpc",
            string.format("proxy node=%s service=%s", target.node, tostring(target.service)),
            ok and "cluster.proxy 返回空句柄" or proxy
        )
        return nil, base_error.call_fail
    end
    Rpc._proxies[key] = proxy
    return proxy, nil
end

---@param target network.RpcAddress
---@return integer|string?
local function resolve_target_unbounded(target)
    if not validate_target(target) then
        ---@cast target integer|string
        return target
    end
    ---@cast target network.RpcTarget
    local proxy = resolve_remote_via_cluster_proxy(target)
    return proxy
end

---@param remote_list { key: string, node: string, service: string|integer }[]
---@param timeout_ticks integer
---@return table<string, integer|string> resolved_map
---@return table<string, base_error> error_map
---@return integer elapsed_ticks
local function resolve_remotes_bounded(remote_list, timeout_ticks)
    local resolved_map = {}
    local error_map = {}
    if #remote_list == 0 then
        return resolved_map, error_map, 0
    end

    local clusterd = get_clusterd()
    if not clusterd or type(skynet.request) ~= "function" then
        local started_at = current_ticks()
        for i = 1, #remote_list do
            local item = remote_list[i]
            local proxy, err_code = resolve_remote_via_cluster_proxy(item)
            if proxy then
                resolved_map[item.key] = proxy
            else
                error_map[item.key] = err_code or base_error.call_fail
            end
        end
        return resolved_map, error_map, compute_elapsed_ticks(started_at)
    end

    local started_at = current_ticks()
    local pending = {}
    local req_to_item = {}
    local ok, err = pcall(function()
        local requests = skynet.request()
        for i = 1, #remote_list do
            local item = remote_list[i]
            local req = table.pack(clusterd, "lua", "proxy", item.node, item.service)
            req_to_item[req] = item
            pending[item.key] = item
            requests:add(req)
        end
        for req, response in requests:select(timeout_ticks) do
            local item = req_to_item[req]
            if item ~= nil then
                pending[item.key] = nil
                local proxy = type(response) == "table" and response[1] or nil
                if is_valid_service_addr(proxy) then
                    Rpc._proxies[item.key] = proxy
                    resolved_map[item.key] = proxy
                else
                    log.failure(
                        "network.rpc",
                        string.format("proxy node=%s service=%s", item.node, tostring(item.service)),
                        response == false and "clusterd proxy 调用失败" or "clusterd proxy 返回空句柄"
                    )
                    error_map[item.key] = base_error.call_fail
                end
            end
        end
    end)

    local elapsed = compute_elapsed_ticks(started_at)
    if not ok then
        log.failure("network.rpc", "proxy", err)
        for key in pairs(pending) do
            if resolved_map[key] == nil and error_map[key] == nil then
                error_map[key] = base_error.call_fail
            end
        end
        return resolved_map, error_map, elapsed
    end

    for key, item in pairs(pending) do
        log.failure(
            "network.rpc",
            string.format("proxy node=%s service=%s", item.node, tostring(item.service)),
            string.format("proxy 解析超时 timeout_ticks=%d", timeout_ticks)
        )
        error_map[key] = base_error.timeout
    end
    return resolved_map, error_map, elapsed
end

---@param target network.RpcAddress
---@param timeout_ticks integer
---@return integer|string? address
---@return base_error? err_code
---@return integer elapsed_ticks
local function resolve_target_bounded(target, timeout_ticks)
    if not validate_target(target) then
        ---@cast target integer|string
        return target, nil, 0
    end
    ---@cast target network.RpcTarget
    local key = proxy_key(target.node, target.service)
    local cached = Rpc._proxies[key]
    if cached ~= nil then
        return cached, nil, 0
    end
    local resolved_map, error_map, elapsed = resolve_remotes_bounded({
        {
            key = key,
            node = target.node,
            service = target.service,
        },
    }, timeout_ticks)
    local address = resolved_map[key]
    if address ~= nil then
        return address, nil, elapsed
    end
    return nil, error_map[key] or base_error.call_fail, elapsed
end

---@param ticks any
---@return integer
local function validate_timeout_ticks(ticks)
    assert(
        type(ticks) == "number" and ticks % 1 == 0 and ticks > 0,
        "timeout_ticks 必须是正整数"
    )
    return ticks
end

---@param method any
local function validate_method(method)
    assert(type(method) == "string" and method ~= "", "RPC 方法名必须是非空字符串")
end

---构造跨节点远程 RPC 目标描述。
---@param node string
---@param service string|integer
---@return network.RpcTarget
function Rpc.remote(node, service)
    assert(type(node) == "string" and node ~= "", "远端节点名必须是非空字符串")
    assert(is_valid_service_addr(service), "远端服务名必须是非空字符串或正整数地址")
    return {
        node = node,
        service = service,
    }
end

---清理指定远端节点对应的全部代理句柄缓存（用于节点重连或重建后刷新路由）。
---@param node string
function Rpc.invalidate(node)
    assert(type(node) == "string" and node ~= "", "节点名必须是非空字符串")
    local prefix = node .. "\0"
    local prefix_len = #prefix
    for key in pairs(Rpc._proxies) do
        if key:sub(1, prefix_len) == prefix then
            Rpc._proxies[key] = nil
        end
    end
end

---原地清空全部远端代理缓存。
function Rpc.clear_cache()
    for key in pairs(Rpc._proxies) do
        Rpc._proxies[key] = nil
    end
end

---统一本地或跨节点带默认超时（300 ticks）的同步 RPC 调用。
---@param target network.RpcAddress
---@param method string
---@param ... any
---@return base_error
---@return any ...
function Rpc.call(target, method, ...)
    validate_method(method)
    local address, err_code, elapsed = resolve_target_bounded(target, DEFAULT_TIMEOUT_TICKS)
    if not address then
        return err_code or base_error.call_fail
    end
    if elapsed > 0 then
        local remaining = DEFAULT_TIMEOUT_TICKS - elapsed
        if remaining <= 0 then
            return base_error.timeout
        end
        return base_rpc.call_timeout(remaining, address, method, ...)
    end
    return base_rpc.call(address, method, ...)
end

---统一本地或跨节点自定义超时（ticks）的同步 RPC 调用。
---@param target network.RpcAddress
---@param timeout_ticks integer
---@param method string
---@param ... any
---@return base_error
---@return any ...
function Rpc.call_timeout(target, timeout_ticks, method, ...)
    validate_timeout_ticks(timeout_ticks)
    validate_method(method)
    local address, err_code, elapsed = resolve_target_bounded(target, timeout_ticks)
    if not address then
        return err_code or base_error.call_fail
    end
    local remaining = timeout_ticks - elapsed
    if remaining <= 0 then
        return base_error.timeout
    end
    return base_rpc.call_timeout(remaining, address, method, ...)
end

---统一本地或跨节点无超时同步 RPC 调用（仅限持久化或关服等不可中断路径）。
---@param target network.RpcAddress
---@param method string
---@param ... any
---@return base_error
---@return any ...
function Rpc.call_no_timeout(target, method, ...)
    validate_method(method)
    local address = resolve_target_unbounded(target)
    if not address then
        return base_error.call_fail
    end
    return base_rpc.call_no_timeout(address, method, ...)
end

---统一本地或跨节点非阻塞异步发送（远端走 `cluster.send` 不让出，不传协议名 `"lua"`）。
---@param target network.RpcAddress
---@param method string
---@param ... any
---@return base_error
function Rpc.send(target, method, ...)
    validate_method(method)
    if not validate_target(target) then
        ---@cast target integer|string
        return base_rpc.send(target, method, ...)
    end
    ---@cast target network.RpcTarget
    -- Skynet cluster.send(node, addr, ...) 直接把参数打包给远端 clusteragent，再由后者按 lua 协议投递。
    local ok, err = pcall(cluster.send, target.node, target.service, method, ...)
    if not ok then
        log.failure(
            "network.rpc",
            string.format("send node=%s service=%s method=%s", target.node, tostring(target.service), method),
            err
        )
        return base_error.call_fail
    end
    return base_error.succ
end

---@param target_map table<any, integer|string>
---@param budget_ticks integer
---@param method string
---@param args table
---@param results table<any, network.RpcSelectResult>
local function run_select_batch(target_map, budget_ticks, method, args, results)
    if next(target_map) == nil then
        return
    end
    if budget_ticks <= 0 then
        for key in pairs(target_map) do
            if results[key] == nil then
                results[key] = { code = base_error.timeout }
            end
        end
        return
    end

    local pending_keys = {}
    local req_to_key = {}
    local ok, err = pcall(function()
        local requests = skynet.request()
        for key, address in pairs(target_map) do
            local req = table.pack(address, "lua", method, table.unpack(args, 1, args.n))
            req_to_key[req] = key
            pending_keys[key] = true
            requests:add(req)
        end
        for req, response in requests:select(budget_ticks) do
            local key = req_to_key[req]
            if key ~= nil then
                pending_keys[key] = nil
                if response and response[1] ~= nil then
                    local values = table.pack(table.unpack(response, 2, response.n))
                    results[key] = {
                        code = response[1],
                        value = response[2],
                        values = values,
                    }
                else
                    results[key] = { code = base_error.call_fail }
                end
            end
        end
    end)

    if not ok then
        log.failure("network.rpc", string.format("select_call method=%s", method), err)
        for key in pairs(target_map) do
            if results[key] == nil then
                results[key] = { code = base_error.call_fail }
            end
        end
        return
    end

    for key in pairs(pending_keys) do
        if results[key] == nil then
            results[key] = { code = base_error.timeout }
        end
    end
end

---并行向一组本地或跨节点目标（数组或键值表）发起有界超时 RPC 扇出，按原键返回各目标结果。
---@param targets table<any, network.RpcAddress>
---@param timeout_ticks integer? 默认 300 ticks
---@param method string
---@param ... any
---@return table<any, network.RpcSelectResult>
function Rpc.select_call(targets, timeout_ticks, method, ...)
    assert(type(targets) == "table", "targets 必须是 table")
    local ticks = timeout_ticks == nil and DEFAULT_TIMEOUT_TICKS or validate_timeout_ticks(timeout_ticks)
    validate_method(method)

    local results = {}
    if next(targets) == nil then
        return results
    end

    local resolved = {}
    local pending_remotes = {}
    local remote_keys_by_pkey = {}
    local uncached_list = {}

    for key, target in pairs(targets) do
        if not validate_target(target) then
            ---@cast target integer|string
            resolved[key] = target
        else
            ---@cast target network.RpcTarget
            local pkey = proxy_key(target.node, target.service)
            local cached = Rpc._proxies[pkey]
            if cached ~= nil then
                resolved[key] = cached
            else
                pending_remotes[key] = pkey
                local keys = remote_keys_by_pkey[pkey]
                if not keys then
                    keys = {}
                    remote_keys_by_pkey[pkey] = keys
                    uncached_list[#uncached_list + 1] = {
                        key = pkey,
                        node = target.node,
                        service = target.service,
                    }
                end
                keys[#keys + 1] = key
            end
        end
    end

    local args = table.pack(...)
    if #uncached_list == 0 then
        run_select_batch(resolved, ticks, method, args, results)
        return results
    end

    local clusterd = get_clusterd()
    local can_pipeline = clusterd ~= nil
        and type(skynet.request) == "function"
        and type(skynet.fork) == "function"
        and type(skynet.wait) == "function"
        and type(skynet.wakeup) == "function"

    if can_pipeline then
        local started_at = current_ticks()
        local state = { active = 0, waiter = nil }

        ---@param batch_targets table<any, integer|string>
        ---@param budget_ticks integer
        local function spawn_batch(batch_targets, budget_ticks)
            if next(batch_targets) == nil then
                return
            end
            if budget_ticks <= 0 then
                for key in pairs(batch_targets) do
                    if results[key] == nil then
                        results[key] = { code = base_error.timeout }
                    end
                end
                return
            end
            state.active = state.active + 1
            local fork_ok, fork_err = pcall(skynet.fork, function()
                local guard <close> = setmetatable({ state = state }, fork_wait_guard_mt)
                local _ = guard
                run_select_batch(batch_targets, budget_ticks, method, args, results)
            end)
            if not fork_ok then
                state.active = state.active - 1
                log.failure("network.rpc", string.format("select_call fork method=%s", method), fork_err)
                for key in pairs(batch_targets) do
                    if results[key] == nil then
                        results[key] = { code = base_error.call_fail }
                    end
                end
            end
        end

        -- 立即并行派发已就绪（本地 + 已缓存远端）目标，不被慢或挂起的未缓存远端代理阻塞。
        if next(resolved) ~= nil then
            spawn_batch(resolved, ticks)
        end

        local pending_items = {}
        local req_to_item = {}
        local ok, err = pcall(function()
            local proxy_requests = skynet.request()
            for i = 1, #uncached_list do
                local item = uncached_list[i]
                local req = table.pack(clusterd, "lua", "proxy", item.node, item.service)
                req_to_item[req] = item
                pending_items[item.key] = item
                proxy_requests:add(req)
            end
            for req, response in proxy_requests:select(ticks) do
                local item = req_to_item[req]
                if item ~= nil then
                    pending_items[item.key] = nil
                    local proxy = type(response) == "table" and response[1] or nil
                    local keys = remote_keys_by_pkey[item.key]
                    if is_valid_service_addr(proxy) then
                        Rpc._proxies[item.key] = proxy
                        local remaining = ticks - compute_elapsed_ticks(started_at)
                        local batch = {}
                        for j = 1, #keys do
                            batch[keys[j]] = proxy
                        end
                        spawn_batch(batch, remaining)
                    else
                        log.failure(
                            "network.rpc",
                            string.format("proxy node=%s service=%s", item.node, tostring(item.service)),
                            response == false and "clusterd proxy 调用失败" or "clusterd proxy 返回空句柄"
                        )
                        for j = 1, #keys do
                            results[keys[j]] = { code = base_error.call_fail }
                        end
                    end
                end
            end
        end)

        if not ok then
            log.failure("network.rpc", string.format("select_call proxy method=%s", method), err)
            for pkey in pairs(pending_items) do
                local keys = remote_keys_by_pkey[pkey]
                for j = 1, #keys do
                    if results[keys[j]] == nil then
                        results[keys[j]] = { code = base_error.call_fail }
                    end
                end
            end
        else
            for pkey, item in pairs(pending_items) do
                log.failure(
                    "network.rpc",
                    string.format("proxy node=%s service=%s", item.node, tostring(item.service)),
                    string.format("proxy 解析超时 timeout_ticks=%d", ticks)
                )
                local keys = remote_keys_by_pkey[pkey]
                for j = 1, #keys do
                    results[keys[j]] = { code = base_error.timeout }
                end
            end
        end

        while state.active > 0 do
            local co = coroutine.running()
            state.waiter = co
            skynet.wait(co)
        end
        return results
    end

    -- 缺少 fork/wait/wakeup（极简单测 mock）时的两阶段回退路径。
    local resolved_proxies, proxy_errors, elapsed = resolve_remotes_bounded(uncached_list, ticks)
    local remaining_ticks = ticks - elapsed
    for key, pkey in pairs(pending_remotes) do
        local address = resolved_proxies[pkey]
        if address then
            resolved[key] = address
        else
            results[key] = { code = proxy_errors[pkey] or base_error.call_fail }
        end
    end

    run_select_batch(resolved, remaining_ticks, method, args, results)
    return results
end

return Rpc
