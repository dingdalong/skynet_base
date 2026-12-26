local Scope = require("testkit.modules")
local base_error = require("base_error")
local Loader = require("config.loader")

---构造内存仿真 Redis 客户端，覆盖键值、集合、哈希、pipeline、Lua 解锁/续期脚本。
local function make_fake_redis()
    local kv = {}
    local sets = {}
    local hashes = {}
    local ttls = {}
    local disconnected = false
    local pings = 0

    local db = {}
    function db:ping()
        pings = pings + 1
        return "PONG"
    end

    function db:disconnect()
        disconnected = true
    end

    function db:get(key)
        return kv[key]
    end

    function db:set(key, val, mode, exp_unit, ttl)
        if mode == "NX" and kv[key] ~= nil then
            return nil
        end
        kv[key] = tostring(val)
        if exp_unit == "EX" or exp_unit == "PX" then
            ttls[key] = ttl
        end
        return "OK"
    end

    function db:setex(key, ttl, val)
        kv[key] = tostring(val)
        ttls[key] = ttl
        return "OK"
    end

    function db:setnx(key, val)
        if kv[key] ~= nil then
            return 0
        end
        kv[key] = tostring(val)
        return 1
    end

    function db:del(...)
        local removed = 0
        for i = 1, select("#", ...) do
            local k = select(i, ...)
            if kv[k] ~= nil or sets[k] ~= nil or hashes[k] ~= nil then
                kv[k], sets[k], hashes[k], ttls[k] = nil, nil, nil, nil
                removed = removed + 1
            end
        end
        return removed
    end

    function db:exists(key)
        return kv[key] ~= nil or sets[key] ~= nil or hashes[key] ~= nil
    end

    function db:expire(key, ttl)
        if kv[key] == nil then
            return 0
        end
        ttls[key] = ttl
        return 1
    end

    function db:pexpire(key, ttl_ms)
        if kv[key] == nil then
            return 0
        end
        ttls[key] = ttl_ms
        return 1
    end

    function db:ttl(key)
        return ttls[key] or -1
    end

    function db:pttl(key)
        return ttls[key] or -1
    end

    function db:incr(key)
        local next_v = (tonumber(kv[key]) or 0) + 1
        kv[key] = tostring(next_v)
        return next_v
    end

    function db:incrby(key, delta)
        local next_v = (tonumber(kv[key]) or 0) + delta
        kv[key] = tostring(next_v)
        return next_v
    end

    function db:decr(key)
        local next_v = (tonumber(kv[key]) or 0) - 1
        kv[key] = tostring(next_v)
        return next_v
    end

    function db:mget(...)
        local res = {}
        for i = 1, select("#", ...) do
            res[i] = kv[select(i, ...)]
        end
        return res
    end

    function db:pipeline(ops, resp)
        for _, op in ipairs(ops) do
            local cmd = string.lower(op[1])
            local out = self[cmd](self, table.unpack(op, 2))
            if resp then
                resp[#resp + 1] = { ok = true, out = out }
            end
        end
        return true, resp
    end

    function db:hset(key, ...)
        hashes[key] = hashes[key] or {}
        local added = 0
        local argc = select("#", ...)
        for i = 1, argc, 2 do
            local f = select(i, ...)
            local v = select(i + 1, ...)
            if hashes[key][f] == nil then
                added = added + 1
            end
            hashes[key][f] = tostring(v)
        end
        return added
    end

    function db:hget(key, field)
        return hashes[key] and hashes[key][field] or nil
    end

    function db:sadd(key, ...)
        sets[key] = sets[key] or {}
        local added = 0
        for i = 1, select("#", ...) do
            local m = tostring(select(i, ...))
            if not sets[key][m] then
                sets[key][m] = true
                added = added + 1
            end
        end
        return added
    end

    function db:srem(key, ...)
        if not sets[key] then
            return 0
        end
        local removed = 0
        for i = 1, select("#", ...) do
            local m = tostring(select(i, ...))
            if sets[key][m] then
                sets[key][m] = nil
                removed = removed + 1
            end
        end
        return removed
    end

    function db:sismember(key, m)
        return sets[key] ~= nil and sets[key][tostring(m)] == true
    end

    function db:eval(script, numkeys, ...)
        assert(numkeys == 1)
        local key, token, ttl_ms = ...
        if script:find("DEL", 1, true) then
            if kv[key] == token then
                kv[key] = nil
                ttls[key] = nil
                return 1
            end
            return 0
        end
        if script:find("PEXPIRE", 1, true) then
            if kv[key] == token then
                ttls[key] = ttl_ms
                return 1
            end
            return 0
        end
        return nil
    end

    return {
        db = db,
        kv = kv,
        ttls = ttls,
        is_disconnected = function() return disconnected end,
        pings = function() return pings end,
    }
end

describe("redis.base 与 helper.redis_lock", function()
    local scope
    local RedisBase
    local RedisLock

    before_each(function()
        scope = Scope.new({
            ["redis.base"] = false,
            ["helper.redis_lock"] = false,
            log = false,
            skynet = {
                error = function() end,
            },
        })
        RedisBase = require("redis.base")
        RedisLock = require("helper.redis_lock")
    end)

    after_each(function()
        scope:restore()
    end)

    it("config.loader 校验单机与集群 Redis 配置", function()
        local base_common = {
            worker_thread = 4,
            runtime = {
                control_dir = "/tmp",
                base_root = "./",
                skynet_root = "./3rd/skynet/",
            },
            redis = Loader.redis({ key_prefix = "game:" }),
        }
        local built = Loader.build(base_common)
        assert.are.equal("127.0.0.1", built.redis.host)
        assert.are.equal(6379, built.redis.port)
        assert.are.equal("redis.base", built.redis.service)
        assert.are.equal("game:", built.redis.key_prefix)

        local cluster_cfg = Loader.build(base_common, {
            redis = {
                cluster_nodes = { "10.0.0.1:6379", "10.0.0.2:6379" },
            },
        })
        assert.same({ "10.0.0.1:6379", "10.0.0.2:6379" }, cluster_cfg.redis.cluster_nodes)

        assert.has_error(function()
            Loader.build(base_common, { redis = { port = 70000 } })
        end)
        assert.has_error(function()
            Loader.build(base_common, { redis = { key_prefix = "bad prefix" } })
        end)
        assert.has_error(function()
            Loader.build(base_common, { redis = { cluster_nodes = { "not_an_endpoint" } } })
        end)
    end)

    it("redis.base 支持前缀、基础读写、pipeline msetex、原子锁与优雅关闭", function()
        local fake = make_fake_redis()
        local connect_conf
        local svc = RedisBase:new()
        svc:init({
            deps = {
                cfg = {
                    redis = {
                        host = "127.0.0.1",
                        port = 6379,
                        db = 2,
                        password = "secret",
                        keepalive_sec = 0,
                        key_prefix = "s1:",
                    },
                },
                redis = {
                    connect = function(conf)
                        connect_conf = conf
                        return fake.db
                    end,
                },
            },
        })

        assert.are.equal("127.0.0.1", connect_conf.host)
        assert.are.equal(6379, connect_conf.port)
        assert.are.equal(2, connect_conf.db)
        assert.are.equal("secret", connect_conf.auth)
        assert.are.equal("PONG", svc:ping({}))

        svc:set({}, "k1", "v1")
        assert.are.equal("v1", fake.kv["s1:k1"])
        assert.are.equal("v1", svc:get({}, "k1"))
        assert.is_true(svc:exists({}, "k1"))
        assert.is_false(svc:setnx({}, "k1", "v2", 30))
        assert.is_true(svc:setnx({}, "k2", "v2", 30))
        assert.are.equal(30, fake.ttls["s1:k2"])

        assert.is_true(svc:msetex({}, { p1 = "a", p2 = "b" }, 120))
        assert.same({ "a", "b" }, svc:mget({}, { "p1", "p2" }))

        assert.are.equal(1, svc:sadd({}, "names", "Alice"))
        assert.are.equal(0, svc:sadd({}, "names", "Alice"))
        assert.is_true(svc:sismember({}, "names", "Alice"))
        assert.are.equal(1, svc:srem({}, "names", "Alice"))
        assert.is_false(svc:sismember({}, "names", "Alice"))

        assert.are.equal(1, svc:hset({}, "h1", "lv", 10))
        assert.are.equal("10", svc:hget({}, "h1", "lv"))
        assert.are.equal(1, svc:incr({}, "cnt"))
        assert.are.equal(6, svc:incrby({}, "cnt", 5))
        assert.are.equal(5, svc:decr({}, "cnt"))

        -- 原子锁：抢占、互斥、错 token 拒绝续期/解锁、正确 token 续期并解锁
        assert.is_true(svc:lock({}, "login:acc1", "tok-1", 5000))
        assert.is_false(svc:lock({}, "login:acc1", "tok-2", 5000))
        assert.is_false(svc:renew_lock({}, "login:acc1", "tok-2", 9000))
        assert.is_false(svc:unlock({}, "login:acc1", "tok-2"))
        assert.is_true(svc:renew_lock({}, "login:acc1", "tok-1", 9000))
        assert.are.equal(9000, fake.ttls["s1:login:acc1"])
        assert.is_true(svc:unlock({}, "login:acc1", "tok-1"))
        assert.is_true(svc:lock({}, "login:acc1", "tok-2", 5000))

        assert.is_true(svc:close())
        assert.is_true(fake.is_disconnected())
    end)

    it("redis.base 支持 Cluster 模式初始化、按键路由 msetex/跨槽 del 与关闭清理（B-05）", function()
        local conn_a = make_fake_redis()
        local conn_b = make_fake_redis()
        local closed_cluster = false
        local startup_seen
        local direct_pipeline_calls = 0

        local orig_pipe_a = conn_a.db.pipeline
        conn_a.db.pipeline = function(...)
            direct_pipeline_calls = direct_pipeline_calls + 1
            return orig_pipe_a(...)
        end
        local orig_pipe_b = conn_b.db.pipeline
        conn_b.db.pipeline = function(...)
            direct_pipeline_calls = direct_pipeline_calls + 1
            return orig_pipe_b(...)
        end

        local function pick_conn(k)
            return k:find("a", 1, true) and conn_a.db or conn_b.db
        end

        local cluster_client = {
            slots = { [1] = { host = "10.0.0.1", port = 6379 }, [2] = { host = "10.0.0.2", port = 6379 } },
            connections = { a = conn_a.db, b = conn_b.db },
            -- 严格模拟 skynet.db.redis.cluster:get_random_connection() 内部执行一次 conn:ping() == "PONG" 的真实行为。
            get_random_connection = function()
                assert(conn_a.db:ping() == "PONG", "Can't reach a single startup node.")
                return conn_a.db
            end,
            keyslot = function(_, k)
                return k:find("a", 1, true) and 1 or 2
            end,
            get_connection_by_slot = function(_, slot)
                return slot == 1 and conn_a.db or conn_b.db
            end,
            setex = function(_, k, ttl, v)
                return pick_conn(k):setex(k, ttl, v)
            end,
            get = function(_, k)
                return pick_conn(k):get(k)
            end,
            del = function(_, ...)
                -- 模拟 Redis Cluster 拒绝跨槽多键 DEL
                if select("#", ...) > 1 then
                    error("CROSSSLOT Keys in request don't hash to the same slot")
                end
                local k = ...
                return pick_conn(k):del(k)
            end,
            close_all_connection = function()
                closed_cluster = true
            end,
        }

        local svc = RedisBase:new()
        svc:init({
            deps = {
                cfg = {
                    redis = {
                        cluster_nodes = { "10.0.0.1:6379", "10.0.0.2:6379" },
                        keepalive_sec = 0,
                        key_prefix = "c:",
                    },
                },
                rediscluster = {
                    new = function(nodes)
                        startup_seen = nodes
                        return cluster_client
                    end,
                },
            },
        })

        assert.is_true(svc.is_cluster)
        -- 复用 get_random_connection() 内部探活：启动恰好发出 1 次 PING，ping() 恰好再发出 1 次 PING，绝不重复发送。
        assert.are.equal(1, conn_a.pings())
        assert.are.equal("PONG", svc:ping({}))
        assert.are.equal(2, conn_a.pings())
        assert.same({
            { host = "10.0.0.1", port = 6379 },
            { host = "10.0.0.2", port = 6379 },
        }, startup_seen)

        -- 集群 msetex 经集群客户端按键路由（不绕过驱动直调裸 conn:pipeline），保留 MOVED/ASK 重定向能力
        assert.is_true(svc:msetex({}, { alpha = "1", beta = "2", zzz = "3" }, 60))
        assert.are.equal(0, direct_pipeline_calls)
        assert.same({ "1", "3" }, svc:mget({}, { "alpha", "zzz" }))

        -- 集群多键 del 按键路由不触发 CROSSSLOT，返回实际删除总数
        assert.are.equal(2, svc:del({}, "alpha", "zzz", "missing_key"))
        assert.same({ nil, "2", nil }, svc:mget({}, { "alpha", "beta", "zzz" }))

        assert.is_true(svc:close())
        assert.is_true(closed_cluster)
    end)

    it("redis.base 集群启动空槽位或探活失败时必须 fail-fast 并回收连接，ping 真实探活不假返回（B-01）", function()
        -- 1. 上游 cluster.new 吞掉连接/鉴权错误返回空 slots={}：init 必须抛错并清理连接
        local closed_empty = false
        local svc_empty = RedisBase:new()
        assert.error_matches(function()
            svc_empty:init({
                deps = {
                    cfg = { redis = { cluster_nodes = { "10.0.0.1:6379" }, keepalive_sec = 0 } },
                    rediscluster = {
                        new = function()
                            return {
                                slots = {},
                                close_all_connection = function() closed_empty = true end,
                            }
                        end,
                    },
                },
            })
        end, "集群槽位表为空")
        assert.is_true(closed_empty)
        assert.is_nil(svc_empty.db)

        -- 2. 槽位非空但启动探活失败：init 同样必须抛错并清理连接
        local closed_bad_ping = false
        local svc_bad = RedisBase:new()
        assert.error_matches(function()
            svc_bad:init({
                deps = {
                    cfg = { redis = { cluster_nodes = { "10.0.0.1:6379" }, keepalive_sec = 0 } },
                    rediscluster = {
                        new = function()
                            return {
                                slots = { [0] = { host = "10.0.0.1", port = 6379 } },
                                get_random_connection = function()
                                    error("Can't reach a single startup node.")
                                end,
                                close_all_connection = function() closed_bad_ping = true end,
                            }
                        end,
                    },
                },
            })
        end, "Can't reach a single startup node")
        assert.is_true(closed_bad_ping)
        assert.is_nil(svc_bad.db)

        -- 3. 运行期集群不可达时 ping() 必须报错，绝不假返回 PONG；正常时复用驱动内部单次 PING 不重复发包
        local reachable = true
        local conn = make_fake_redis()
        local svc_live = RedisBase:new()
        svc_live:init({
            deps = {
                cfg = { redis = { cluster_nodes = { "10.0.0.1:6379" }, keepalive_sec = 0 } },
                rediscluster = {
                    new = function()
                        return {
                            slots = { [0] = { host = "10.0.0.1", port = 6379 } },
                            get_random_connection = function()
                                if not reachable then
                                    error("cluster down")
                                end
                                assert(conn.db:ping() == "PONG")
                                return conn.db
                            end,
                            close_all_connection = function() end,
                        }
                    end,
                },
            },
        })
        assert.are.equal(1, conn.pings())
        assert.are.equal("PONG", svc_live:ping({}))
        assert.are.equal(2, conn.pings())
        reachable = false
        assert.error_matches(function()
            svc_live:ping({})
        end, "cluster down")
        assert.is_true(svc_live:close())

        -- 4. 单机模式启动探活失败同样断开并抛错
        local disconnected = false
        local svc_single = RedisBase:new()
        assert.error_matches(function()
            svc_single:init({
                deps = {
                    cfg = { redis = { host = "127.0.0.1", port = 6379, keepalive_sec = 0 } },
                    redis = {
                        connect = function()
                            return {
                                ping = function() error("NOAUTH") end,
                                disconnect = function() disconnected = true end,
                            }
                        end,
                    },
                },
            })
        end, "NOAUTH")
        assert.is_true(disconnected)
        assert.is_nil(svc_single.db)
    end)

    it("helper.redis_lock 通过 <close> 守卫确定性解锁，区分锁冲突与 RPC 故障", function()
        local fake = make_fake_redis()
        local svc = RedisBase:new()
        svc:init({
            deps = {
                cfg = { redis = { host = "127.0.0.1", port = 6379, keepalive_sec = 0 } },
                redis = { connect = function() return fake.db end },
            },
        })

        local rpc_fail = false
        local mock_rpc = {
            call_timeout = function(_addr, _ticks, cmd, ...)
                if rpc_fail then
                    return base_error.timeout
                end
                return base_error.succ, svc[cmd](svc, {}, ...)
            end,
        }

        -- 正常块结束自动释放
        do
            local guard <close>, token = RedisLock.acquire("login:u1", 5000, { rpc = mock_rpc })
            assert.is_not_nil(guard)
            assert.is_string(token)
            assert.is_true(guard:is_held())

            -- 竞争者拿不到锁，返回 "locked"
            local g2, err2 = RedisLock.acquire("login:u1", 5000, { rpc = mock_rpc })
            assert.is_nil(g2)
            assert.are.equal("locked", err2)

            assert.is_true(guard:renew(8000))
            assert.are.equal(8000, fake.ttls["login:u1"])
        end
        assert.is_nil(fake.kv["login:u1"])

        -- 临界区抛异常依然经 <close> 确定性解锁
        local ok = pcall(function()
            RedisLock.with_lock("login:u2", 5000, function(guard)
                assert.is_true(guard:is_held())
                error("critical failure")
            end, { rpc = mock_rpc })
        end)
        assert.is_false(ok)
        assert.is_nil(fake.kv["login:u2"])

        -- Redis RPC 故障返回 "rpc_failed"
        rpc_fail = true
        local g3, err3 = RedisLock.acquire("login:u3", 5000, { rpc = mock_rpc })
        assert.is_nil(g3)
        assert.are.equal("rpc_failed", err3)
    end)

    it("集群心跳 _keepalive 先拍节点快照，ping 期间增删 connections 不会触发 invalid key to next", function()
        local pinged = {}
        local mutated = false
        local deleted_current = nil
        local deleted_other = nil
        local connections = {}

        local function make_node_conn(name)
            return {
                ping = function()
                    pinged[name] = (pinged[name] or 0) + 1
                    if not mutated then
                        mutated = true
                        -- 在首次 ping 挂起窗口内同时删除当前正在 ping 的节点本身与一个未遍历节点，
                        -- 再大量插入新键迫使 Lua 哈希表 rehash：未拍快照的 pairs(db.connections) 恢复后必报 invalid key to 'next'。
                        deleted_current = name
                        connections[name] = nil
                        for other in pairs(connections) do
                            if other ~= name and not pinged[other] then
                                deleted_other = other
                                connections[other] = nil
                                break
                            end
                        end
                        for i = 1, 32 do
                            connections["10.0.1." .. tostring(i) .. ":6379"] = {
                                ping = function()
                                    pinged["new_" .. tostring(i)] = true
                                    return "PONG"
                                end,
                            }
                        end
                    end
                    return "PONG"
                end,
            }
        end

        local initial_nodes = {
            "10.0.0.1:6379",
            "10.0.0.2:6379",
            "10.0.0.3:6379",
            "10.0.0.4:6379",
        }
        for i = 1, #initial_nodes do
            connections[initial_nodes[i]] = make_node_conn(initial_nodes[i])
        end

        local svc = RedisBase:new()
        svc:init({
            deps = {
                cfg = { redis = { cluster_nodes = { "10.0.0.1:6379" }, keepalive_sec = 0 } },
                rediscluster = {
                    new = function()
                        return {
                            slots = { [0] = { host = "10.0.0.1", port = 6379 } },
                            connections = connections,
                            get_random_connection = function()
                                return {
                                    ping = function()
                                        return "PONG"
                                    end,
                                }
                            end,
                            close_all_connection = function() end,
                        }
                    end,
                },
            },
        })

        assert.has_no.errors(function()
            svc:_keepalive()
        end)
        assert.is_not_nil(deleted_current)
        assert.are.equal(1, pinged[deleted_current])
        assert.is_not_nil(deleted_other)
        assert.is_nil(pinged[deleted_other])
        local pinged_initial = 0
        for i = 1, #initial_nodes do
            local node = initial_nodes[i]
            if node ~= deleted_other then
                assert.are.equal(1, pinged[node])
                pinged_initial = pinged_initial + 1
            end
        end
        assert.are.equal(#initial_nodes - 1, pinged_initial)
        for i = 1, 32 do
            assert.is_nil(pinged["new_" .. tostring(i)])
        end
        assert.is_true(svc:close())
    end)
end)
