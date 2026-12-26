local class = require("class")
local log = require("log")
local Timer = require("helper.timer")

local UNLOCK_SCRIPT = [[
if redis.call("GET", KEYS[1]) == ARGV[1] then
    return redis.call("DEL", KEYS[1])
end
return 0
]]

local RENEW_LOCK_SCRIPT = [[
if redis.call("GET", KEYS[1]) == ARGV[1] then
    return redis.call("PEXPIRE", KEYS[1], ARGV[2])
end
return 0
]]

---@class redis.BaseDeps
---@field redis table?
---@field rediscluster table?
---@field cfg table?
---@field timer_opts helper.TimerOptions?

---@class redis.BaseInitParams
---@field deps redis.BaseDeps?

---@class redis.Base
---@field new fun(self: redis.Base): redis.Base
---@field db table? Redis 单机或集群客户端实例
---@field is_cluster boolean 是否运行在 Redis Cluster 模式
---@field key_prefix string 全局键前缀
---@field keepalive_sec integer 心跳保活周期（秒，0 表示关闭）
---@field timer helper.Timer? 心跳保活定时器
---@field _deps redis.BaseDeps?
local Redis = class()

Redis.commands = {
    ping = true,
    get = true,
    set = true,
    setex = true,
    setnx = true,
    del = true,
    exists = true,
    expire = true,
    pexpire = true,
    ttl = true,
    pttl = true,
    incr = true,
    incrby = true,
    decr = true,
    mget = true,
    msetex = true,
    hget = true,
    hset = true,
    hmget = true,
    hgetall = true,
    hdel = true,
    sadd = true,
    srem = true,
    sismember = true,
    smembers = true,
    zadd = true,
    zrem = true,
    zrange = true,
    eval = true,
    lock = true,
    unlock = true,
    renew_lock = true,
    raw = true,
}

function Redis:ctor()
    self.db = nil
    self.is_cluster = false
    self.key_prefix = ""
    self.keepalive_sec = 60
    self.timer = nil
    self._deps = nil
end

---@param endpoint string
---@return { host: string, port: integer }
local function parse_endpoint(endpoint)
    local host, raw_port = endpoint:match("^%[(.-)%]:(%d+)$")
    if not host then
        host, raw_port = endpoint:match("^([^:%s]+):(%d+)$")
    end
    local port = raw_port and math.tointeger(raw_port) or nil
    assert(host ~= nil and host ~= "" and port ~= nil and port >= 1 and port <= 65535,
        "无效 Redis 节点地址: " .. tostring(endpoint))
    return {
        host = host,
        port = port,
    }
end

---@param value any
---@param label string
---@return string
local function assert_key(value, label)
    assert(type(value) == "string" and value ~= "", label .. " 必须是非空字符串")
    return value
end

---@param value any
---@param label string
---@return integer
local function assert_positive_int(value, label)
    assert(
        type(value) == "number" and math.type(value) == "integer" and value >= 1,
        label .. " 必须是正整数"
    )
    return value
end

---@param value any
---@return boolean
local function to_redis_bool(value)
    return value == true or value == 1 or value == "OK" or value == "1"
end

---@param key string
---@return string
function Redis:_k(key)
    assert_key(key, "key")
    if self.key_prefix == "" then
        return key
    end
    return self.key_prefix .. key
end

---@return table
function Redis:_client()
    return assert(self.db, "Redis 客户端未初始化或已关闭")
end

function Redis:_keepalive()
    local db = self.db
    if not db then
        return
    end
    if self.is_cluster then
        if type(db.connections) == "table" then
            -- ping 会经 socketchannel 让出协程，并发请求可能增删 connections；先拍节点名快照避免 pairs 报 invalid key to 'next'。
            local node_names = {}
            for node_name in pairs(db.connections) do
                node_names[#node_names + 1] = node_name
            end
            for index = 1, #node_names do
                if self.db ~= db or type(db.connections) ~= "table" then
                    return
                end
                local node_name = node_names[index]
                local conn = db.connections[node_name]
                if type(conn) == "table" and type(conn.ping) == "function" then
                    local ok, err = pcall(conn.ping, conn)
                    if not ok then
                        log.warn("redis", "keepalive", "Redis 集群节点心跳保活失败 node=%s err=%s", tostring(node_name), tostring(err))
                    end
                end
            end
        end
        return
    end
    local ok, err = pcall(db.ping, db)
    if not ok then
        log.warn("redis", "keepalive", "Redis 心跳保活失败 err=%s", tostring(err))
    end
end

---@param params redis.BaseInitParams?
function Redis:init(params)
    local opts = type(params) == "table" and params or {}
    self._deps = opts.deps

    local root_cfg = (self._deps and self._deps.cfg) or require("etc.cfg")
    local cfg = assert(type(root_cfg) == "table" and root_cfg.redis, "缺少 redis 配置")

    self.key_prefix = type(cfg.key_prefix) == "string" and cfg.key_prefix or ""
    self.keepalive_sec = type(cfg.keepalive_sec) == "number" and cfg.keepalive_sec or 60

    if type(cfg.cluster_nodes) == "table" and #cfg.cluster_nodes > 0 then
        local startup_nodes = {}
        for index = 1, #cfg.cluster_nodes do
            startup_nodes[index] = parse_endpoint(cfg.cluster_nodes[index])
        end
        local cluster_mod = (self._deps and self._deps.rediscluster) or require("skynet.db.redis.cluster")
        local cluster_opt = {
            db = cfg.db or 0,
            auth = cfg.password,
        }
        local db = cluster_mod.new(startup_nodes, cluster_opt)
        local ok_probe, probe_err = pcall(function()
            assert(type(db) == "table" and type(db.slots) == "table" and next(db.slots) ~= nil, "集群槽位表为空")
            assert(type(db.get_random_connection) == "function", "集群客户端缺少 get_random_connection")
            -- skynet.db.redis.cluster:get_random_connection() 内部已执行 conn:ping() == "PONG"，
            -- 仅收到 PONG 才返回连接，直接复用其探活结果避免发出第二次重复 PING。
            assert(db:get_random_connection(), "集群无可用节点连接")
        end)
        if not ok_probe then
            if type(db) == "table" and type(db.close_all_connection) == "function" then
                pcall(db.close_all_connection, db)
            end
            error("Redis 集群启动校验失败: " .. tostring(probe_err), 0)
        end
        self.db = db
        self.is_cluster = true
        log.info(
            "redis",
            "init",
            "已连接集群 nodes=%d db=%d prefix=%s",
            #startup_nodes,
            cfg.db or 0,
            self.key_prefix
        )
    else
        local redis_mod = (self._deps and self._deps.redis) or require("skynet.db.redis")
        local db = redis_mod.connect({
            host = cfg.host,
            port = cfg.port,
            db = cfg.db or 0,
            username = cfg.username,
            auth = cfg.password,
        })
        local ok_ping, pong = pcall(function()
            return db:ping()
        end)
        if not ok_ping or pong ~= "PONG" then
            if type(db) == "table" and type(db.disconnect) == "function" then
                pcall(db.disconnect, db)
            end
            error("Redis 启动探活失败: " .. tostring(pong), 0)
        end
        self.db = db
        self.is_cluster = false
        log.info(
            "redis",
            "init",
            "已连接 host=%s port=%d db=%d prefix=%s",
            tostring(cfg.host),
            cfg.port,
            cfg.db or 0,
            self.key_prefix
        )
    end

    if self.keepalive_sec > 0 then
        local timer_opts = (self._deps and self._deps.timer_opts) or { log_tag = "redis" }
        self.timer = Timer:new(timer_opts)
        self.timer:every(self.keepalive_sec, self, "_keepalive")
    end
end

---@return boolean
function Redis:close()
    if self.timer then
        self.timer:close()
        self.timer = nil
    end
    local db = self.db
    self.db = nil
    if db then
        if self.is_cluster and type(db.close_all_connection) == "function" then
            pcall(db.close_all_connection, db)
        elseif type(db.disconnect) == "function" then
            pcall(db.disconnect, db)
        end
    end
    return true
end

---@param _ base.CommandContext
---@return any
function Redis:ping(_)
    local db = self:_client()
    if self.is_cluster then
        assert(type(db.get_random_connection) == "function", "Redis 集群客户端缺少 get_random_connection")
        -- 复用 get_random_connection() 内部的真实 PING == "PONG" 探活，避免重复网络请求。
        assert(db:get_random_connection(), "Redis 集群无可用节点连接")
        return "PONG"
    end
    return db:ping()
end

---@param _ base.CommandContext
---@param key string
---@return string?
function Redis:get(_, key)
    return self:_client():get(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@param value any
---@param ... any
---@return any
function Redis:set(_, key, value, ...)
    assert(value ~= nil, "set value 不能为空")
    return self:_client():set(self:_k(key), value, ...)
end

---@param _ base.CommandContext
---@param key string
---@param ttl_sec integer
---@param value any
---@return any
function Redis:setex(_, key, ttl_sec, value)
    assert_positive_int(ttl_sec, "ttl_sec")
    assert(value ~= nil, "setex value 不能为空")
    return self:_client():setex(self:_k(key), ttl_sec, value)
end

---@param _ base.CommandContext
---@param key string
---@param value any
---@param ttl_sec integer?
---@return boolean
function Redis:setnx(_, key, value, ttl_sec)
    assert(value ~= nil, "setnx value 不能为空")
    local full_key = self:_k(key)
    if ttl_sec ~= nil then
        assert_positive_int(ttl_sec, "ttl_sec")
        return to_redis_bool(self:_client():set(full_key, value, "NX", "EX", ttl_sec))
    end
    return to_redis_bool(self:_client():setnx(full_key, value))
end

---@param _ base.CommandContext
---@param key string
---@param ... string
---@return integer
function Redis:del(_, key, ...)
    local extra = select("#", ...)
    local db = self:_client()
    if extra == 0 then
        return db:del(self:_k(key))
    end
    if self.is_cluster then
        local removed = tonumber(db:del(self:_k(key))) or 0
        for i = 1, extra do
            removed = removed + (tonumber(db:del(self:_k((select(i, ...))))) or 0)
        end
        return removed
    end
    local keys = { self:_k(key) }
    for i = 1, extra do
        keys[i + 1] = self:_k((select(i, ...)))
    end
    return db:del(table.unpack(keys))
end

---@param _ base.CommandContext
---@param key string
---@return boolean
function Redis:exists(_, key)
    return to_redis_bool(self:_client():exists(self:_k(key)))
end

---@param _ base.CommandContext
---@param key string
---@param ttl_sec integer
---@return boolean
function Redis:expire(_, key, ttl_sec)
    assert_positive_int(ttl_sec, "ttl_sec")
    return to_redis_bool(self:_client():expire(self:_k(key), ttl_sec))
end

---@param _ base.CommandContext
---@param key string
---@param ttl_ms integer
---@return boolean
function Redis:pexpire(_, key, ttl_ms)
    assert_positive_int(ttl_ms, "ttl_ms")
    return to_redis_bool(self:_client():pexpire(self:_k(key), ttl_ms))
end

---@param _ base.CommandContext
---@param key string
---@return integer
function Redis:ttl(_, key)
    return self:_client():ttl(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@return integer
function Redis:pttl(_, key)
    return self:_client():pttl(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@return integer
function Redis:incr(_, key)
    return self:_client():incr(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@param delta integer
---@return integer
function Redis:incrby(_, key, delta)
    assert(type(delta) == "number" and math.type(delta) == "integer", "delta 必须是整数")
    return self:_client():incrby(self:_k(key), delta)
end

---@param _ base.CommandContext
---@param key string
---@return integer
function Redis:decr(_, key)
    return self:_client():decr(self:_k(key))
end

---@param _ base.CommandContext
---@param keys string[]
---@return table
function Redis:mget(_, keys)
    assert(type(keys) == "table", "mget keys 必须是数组")
    if #keys == 0 then
        return {}
    end
    local db = self:_client()
    if self.is_cluster then
        local out = {}
        for i = 1, #keys do
            out[i] = db:get(self:_k(keys[i]))
        end
        return out
    end
    local prefixed = {}
    for i = 1, #keys do
        prefixed[i] = self:_k(keys[i])
    end
    return db:mget(table.unpack(prefixed))
end

---批量设置带过期时间的键值对（单机走 `pipeline`，集群经集群客户端按键路由以复用 `MOVED`/`ASK` 重定向）。
---@param _ base.CommandContext
---@param kvs table<string, any>
---@param ttl_sec integer
---@return boolean
function Redis:msetex(_, kvs, ttl_sec)
    assert(type(kvs) == "table", "msetex kvs 必须是 table")
    assert_positive_int(ttl_sec, "ttl_sec")
    if next(kvs) == nil then
        return true
    end
    local db = self:_client()
    if self.is_cluster then
        for key, value in pairs(kvs) do
            assert(value ~= nil, "msetex value 不能为空")
            db:setex(self:_k(key), ttl_sec, tostring(value))
        end
        return true
    end

    local ttl_str = tostring(ttl_sec)
    local ops = {}
    for key, value in pairs(kvs) do
        ops[#ops + 1] = { "setex", self:_k(key), ttl_str, tostring(value) }
    end
    local resp = {}
    db:pipeline(ops, resp)
    for i = 1, #resp do
        assert(resp[i].ok ~= false, "msetex pipeline 失败")
    end
    return true
end

---@param _ base.CommandContext
---@param key string
---@param field string
---@return string?
function Redis:hget(_, key, field)
    assert_key(field, "field")
    return self:_client():hget(self:_k(key), field)
end

---@param _ base.CommandContext
---@param key string
---@param ... any
---@return integer
function Redis:hset(_, key, ...)
    local argc = select("#", ...)
    assert(argc >= 2 and argc % 2 == 0, "hset 参数必须是成对的 field/value")
    return self:_client():hset(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param ... string
---@return table
function Redis:hmget(_, key, ...)
    assert(select("#", ...) >= 1, "hmget 至少需要一个 field")
    return self:_client():hmget(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@return table
function Redis:hgetall(_, key)
    return self:_client():hgetall(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@param ... string
---@return integer
function Redis:hdel(_, key, ...)
    assert(select("#", ...) >= 1, "hdel 至少需要一个 field")
    return self:_client():hdel(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param ... any
---@return integer
function Redis:sadd(_, key, ...)
    assert(select("#", ...) >= 1, "sadd 至少需要一个成员")
    return self:_client():sadd(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param ... any
---@return integer
function Redis:srem(_, key, ...)
    assert(select("#", ...) >= 1, "srem 至少需要一个成员")
    return self:_client():srem(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param member any
---@return boolean
function Redis:sismember(_, key, member)
    assert(member ~= nil, "sismember member 不能为空")
    return to_redis_bool(self:_client():sismember(self:_k(key), member))
end

---@param _ base.CommandContext
---@param key string
---@return table
function Redis:smembers(_, key)
    return self:_client():smembers(self:_k(key))
end

---@param _ base.CommandContext
---@param key string
---@param ... any
---@return integer
function Redis:zadd(_, key, ...)
    local argc = select("#", ...)
    assert(argc >= 2 and argc % 2 == 0, "zadd 参数必须是成对的 score/member")
    return self:_client():zadd(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param ... any
---@return integer
function Redis:zrem(_, key, ...)
    assert(select("#", ...) >= 1, "zrem 至少需要一个成员")
    return self:_client():zrem(self:_k(key), ...)
end

---@param _ base.CommandContext
---@param key string
---@param start_idx integer
---@param stop_idx integer
---@param ... any
---@return table
function Redis:zrange(_, key, start_idx, stop_idx, ...)
    assert(type(start_idx) == "number" and math.type(start_idx) == "integer", "start_idx 必须是整数")
    assert(type(stop_idx) == "number" and math.type(stop_idx) == "integer", "stop_idx 必须是整数")
    return self:_client():zrange(self:_k(key), start_idx, stop_idx, ...)
end

---执行 Lua 脚本（自动为前 `numkeys` 个 KEY 追加 `key_prefix`）。
---@param _ base.CommandContext
---@param script string
---@param numkeys integer
---@param ... any
---@return any
function Redis:eval(_, script, numkeys, ...)
    assert(type(script) == "string" and script ~= "", "eval script 必须是非空字符串")
    assert(type(numkeys) == "number" and math.type(numkeys) == "integer" and numkeys >= 0, "numkeys 必须是非负整数")
    local args = table.pack(...)
    assert(args.n >= numkeys, "eval 传入键数量不足 numkeys")
    for i = 1, numkeys do
        args[i] = self:_k(args[i])
    end
    return self:_client():eval(script, numkeys, table.unpack(args, 1, args.n))
end

---原子获取分布式锁（`SET key token NX PX ttl_ms`）。
---@param _ base.CommandContext
---@param key string
---@param token string
---@param ttl_ms integer
---@return boolean acquired
function Redis:lock(_, key, token, ttl_ms)
    assert_key(token, "token")
    assert_positive_int(ttl_ms, "ttl_ms")
    local res = self:_client():set(self:_k(key), token, "NX", "PX", ttl_ms)
    return to_redis_bool(res)
end

---原子释放分布式锁（仅当锁值匹配 `token` 时删除，防止误删他人锁）。
---@param _ base.CommandContext
---@param key string
---@param token string
---@return boolean released
function Redis:unlock(_, key, token)
    assert_key(token, "token")
    local res = self:_client():eval(UNLOCK_SCRIPT, 1, self:_k(key), token)
    return to_redis_bool(res)
end

---原子续期分布式锁（仅当锁值匹配 `token` 时刷新毫秒 TTL）。
---@param _ base.CommandContext
---@param key string
---@param token string
---@param ttl_ms integer
---@return boolean renewed
function Redis:renew_lock(_, key, token, ttl_ms)
    assert_key(token, "token")
    assert_positive_int(ttl_ms, "ttl_ms")
    local res = self:_client():eval(RENEW_LOCK_SCRIPT, 1, self:_k(key), token, ttl_ms)
    return to_redis_bool(res)
end

---直接透传原生 Redis 命令（不做键前缀改写，供高级或自定义场景使用）。
---@param _ base.CommandContext
---@param command string
---@param ... any
---@return any
function Redis:raw(_, command, ...)
    assert(type(command) == "string" and command:match("^[%a][%w_%-]*$") ~= nil, "无效 Redis 命令: " .. tostring(command))
    local db = self:_client()
    local fn = db[string.lower(command)]
    assert(type(fn) == "function", "不支持的 Redis 命令: " .. command)
    return fn(db, ...)
end

return Redis
