local base_error = require("base_error")
local crypto = require("helper.crypto")
local log = require("log")

local DEFAULT_REDIS_ADDR = ".redis"
local DEFAULT_TIMEOUT_TICKS = 300

---@class helper.RedisLockOptions
---@field redis_addr any? Redis 服务地址（默认 `".redis"`）
---@field token string? 自定义持锁令牌（默认 16 字节随机 hex）
---@field timeout_ticks integer? RPC 超时 tick（默认 300）
---@field rpc table? 可选 RPC 依赖注入（单元测试用）

---@class helper.RedisLockGuard
---@field key string
---@field token string
---@field redis_addr any
---@field timeout_ticks integer
---@field held boolean
---@field _rpc table
local Guard = {}
Guard.__index = Guard

---显式释放锁（幂等），返回是否由当前持有者成功释放。
---@return boolean
function Guard:release()
    if not self.held then
        return false
    end
    self.held = false
    local rpc = self._rpc
    local code, released
    if type(rpc.call_timeout) == "function" then
        code, released = rpc.call_timeout(self.redis_addr, self.timeout_ticks, "unlock", self.key, self.token)
    else
        code, released = rpc.call(self.redis_addr, "unlock", self.key, self.token)
    end
    if code ~= base_error.succ then
        log.warn("redis_lock", "release", "释放分布式锁失败 key=%s code=%s", self.key, tostring(code))
        return false
    end
    return released == true
end

---续期当前持有的锁（仅当仍由本令牌持有时成功）。
---@param ttl_ms integer
---@return boolean
function Guard:renew(ttl_ms)
    assert(type(ttl_ms) == "number" and math.type(ttl_ms) == "integer" and ttl_ms >= 1, "ttl_ms 必须是正整数")
    if not self.held then
        return false
    end
    local rpc = self._rpc
    local code, renewed
    if type(rpc.call_timeout) == "function" then
        code, renewed = rpc.call_timeout(self.redis_addr, self.timeout_ticks, "renew_lock", self.key, self.token, ttl_ms)
    else
        code, renewed = rpc.call(self.redis_addr, "renew_lock", self.key, self.token, ttl_ms)
    end
    if code ~= base_error.succ or renewed ~= true then
        if code == base_error.succ and renewed == false then
            self.held = false
        end
        return false
    end
    return true
end

---@return boolean
function Guard:is_held()
    return self.held
end

function Guard:__close()
    local ok, err = pcall(self.release, self)
    if not ok then
        log.warn("redis_lock", "close", "关闭释放分布式锁异常 key=%s err=%s", self.key, tostring(err))
    end
end

---@class helper.RedisLock
local RedisLock = {}

---获取基于 Redis 的 `<close>` 分布式锁守卫；未抢到返回 `nil, "locked"`，RPC 失败返回 `nil, "rpc_failed"`。
---@param key string
---@param ttl_ms integer
---@param opts helper.RedisLockOptions?
---@return helper.RedisLockGuard? guard
---@return string? token_or_err
function RedisLock.acquire(key, ttl_ms, opts)
    assert(type(key) == "string" and key ~= "", "key 必须是非空字符串")
    assert(type(ttl_ms) == "number" and math.type(ttl_ms) == "integer" and ttl_ms >= 1, "ttl_ms 必须是正整数")
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    local redis_addr = (opts and opts.redis_addr) or DEFAULT_REDIS_ADDR
    local timeout_ticks = (opts and opts.timeout_ticks) or DEFAULT_TIMEOUT_TICKS
    assert(
        type(timeout_ticks) == "number" and math.type(timeout_ticks) == "integer" and timeout_ticks >= 1,
        "timeout_ticks 必须是正整数"
    )
    local token = (opts and opts.token) or crypto.random_hex(16)
    assert(type(token) == "string" and token ~= "", "token 必须是非空字符串")
    local rpc = (opts and opts.rpc) or require("network.rpc")

    local code, acquired
    if type(rpc.call_timeout) == "function" then
        code, acquired = rpc.call_timeout(redis_addr, timeout_ticks, "lock", key, token, ttl_ms)
    else
        code, acquired = rpc.call(redis_addr, "lock", key, token, ttl_ms)
    end
    if code ~= base_error.succ then
        return nil, "rpc_failed"
    end
    if acquired ~= true then
        return nil, "locked"
    end

    ---@type helper.RedisLockGuard
    local guard = setmetatable({
        key = key,
        token = token,
        redis_addr = redis_addr,
        timeout_ticks = timeout_ticks,
        held = true,
        _rpc = rpc,
    }, Guard)
    return guard, token
end

---在分布式锁保护下执行临界区函数（通过 Lua 5.5 `<close>` 守卫确定性解锁）。
---@param key string
---@param ttl_ms integer
---@param fn fun(guard: helper.RedisLockGuard): ...
---@param opts helper.RedisLockOptions?
---@return boolean acquired
---@return any ...
function RedisLock.with_lock(key, ttl_ms, fn, opts)
    assert(type(fn) == "function", "fn 必须是函数")
    local guard <close>, token_or_err = RedisLock.acquire(key, ttl_ms, opts)
    if not guard then
        return false, token_or_err
    end
    return true, fn(guard)
end

return RedisLock
