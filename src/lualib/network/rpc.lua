local skynet = require("skynet")
local cluster = require("skynet.cluster")
local base_rpc = require("rpc")
local base_error = require("base_error")
local log = require("log")

local DEFAULT_TIMEOUT_TICKS = 300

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

---@param target network.RpcAddress
---@return integer|string?
local function resolve_target(target)
    if not validate_target(target) then
        ---@cast target integer|string
        return target
    end
    ---@cast target network.RpcTarget
    local key = proxy_key(target.node, target.service)
    local cached = Rpc._proxies[key]
    if cached ~= nil then
        return cached
    end
    local ok, proxy = pcall(cluster.proxy, target.node, target.service)
    if not ok or not proxy then
        log.failure(
            "network.rpc",
            string.format("proxy node=%s service=%s", target.node, tostring(target.service)),
            ok and "cluster.proxy 返回空句柄" or proxy
        )
        return nil
    end
    Rpc._proxies[key] = proxy
    return proxy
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
    local address = resolve_target(target)
    if not address then
        return base_error.call_fail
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
    local address = resolve_target(target)
    if not address then
        return base_error.call_fail
    end
    return base_rpc.call_timeout(timeout_ticks, address, method, ...)
end

---统一本地或跨节点无超时同步 RPC 调用（仅限持久化或关服等不可中断路径）。
---@param target network.RpcAddress
---@param method string
---@param ... any
---@return base_error
---@return any ...
function Rpc.call_no_timeout(target, method, ...)
    validate_method(method)
    local address = resolve_target(target)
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
    local has_pending = false
    for key, target in pairs(targets) do
        local address = resolve_target(target)
        if address then
            resolved[key] = address
            has_pending = true
        else
            results[key] = { code = base_error.call_fail }
        end
    end
    if not has_pending then
        return results
    end

    local args = table.pack(...)
    local pending_keys = {}
    local req_to_key = {}
    local ok, err = pcall(function()
        local requests = skynet.request()
        for key, address in pairs(resolved) do
            local req = table.pack(address, "lua", method, table.unpack(args, 1, args.n))
            req_to_key[req] = key
            pending_keys[key] = true
            requests:add(req)
        end
        for req, response in requests:select(ticks) do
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
        for key in pairs(resolved) do
            if results[key] == nil then
                results[key] = { code = base_error.call_fail }
            end
        end
        return results
    end

    for key in pairs(pending_keys) do
        results[key] = { code = base_error.timeout }
    end
    return results
end

return Rpc
