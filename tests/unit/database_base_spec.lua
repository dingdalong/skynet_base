local Scope = require("testkit.modules")

describe("database.base", function()
    local scope
    local Database
    local db_service
    local bson_null
    local run_calls
    local find_calls
    local find_one_calls
    local next_reply
    local next_find_rows
    local next_find_one_row

    before_each(function()
        bson_null = "\0\10"
        run_calls = {}
        find_calls = {}
        find_one_calls = {}
        next_reply = { ok = 1, n = 1, nModified = 1 }
        next_find_rows = {}
        next_find_one_row = nil

        local bson_mock = {
            null = bson_null,
            encode = function(tbl)
                return { __bson_encoded = tbl }
            end,
            encode_order = function(...)
                return { __bson_ordered = table.pack(...) }
            end,
        }

        scope = Scope.new({
            ["database.base"] = false,
            ["log"] = false,
            ["bson"] = bson_mock,
            ["skynet.db.mongo"] = {
                client = function()
                    return {
                        getDB = function() return {} end,
                        disconnect = function() end,
                    }
                end,
            },
            skynet = {
                error = function() end,
                now = function() return 0 end,
                sleep = function() end,
            },
        })

        Database = require("database.base")
        db_service = Database:new()
        db_service.db = {
            runCommand = function(_, ...)
                run_calls[#run_calls + 1] = table.pack(...)
                if type(next_reply) == "function" then
                    return next_reply(...)
                end
                return next_reply
            end,
            getCollection = function(self, name)
                -- 模拟 Skynet mongo 驱动回写 db[name] 的行为，验证 get_collection 保护字段不被覆盖
                local col = {
                    find = function(_, filter, projection)
                        local record = {
                            collection = name,
                            filter = filter,
                            projection = projection,
                            sort = nil,
                            skip = nil,
                            limit = nil,
                        }
                        find_calls[#find_calls + 1] = record
                        local idx = 0
                        return {
                            sort = function(cursor, spec)
                                record.sort = spec
                                return cursor
                            end,
                            skip = function(cursor, amount)
                                record.skip = amount
                                return cursor
                            end,
                            limit = function(cursor, amount)
                                record.limit = amount
                                return cursor
                            end,
                            hasNext = function()
                                return idx < #next_find_rows
                            end,
                            next = function()
                                idx = idx + 1
                                return next_find_rows[idx]
                            end,
                            close = function() end,
                        }
                    end,
                    findOne = function(_, filter, projection)
                        find_one_calls[#find_one_calls + 1] = {
                            collection = name,
                            filter = filter,
                            projection = projection,
                        }
                        return next_find_one_row
                    end,
                }
                self[name] = col
                return col
            end,
        }
    end)

    after_each(function()
        scope:restore()
    end)

    it("命令白名单包含扩展数据命令，且不对外暴露保护方法 ensure_indexes", function()
        for _, cmd in ipairs({
            "find",
            "find_one",
            "insert",
            "find_page",
            "replace_one",
            "store_fields",
            "update_fields",
            "delete_one",
            "delete_many",
            "find_and_modify",
        }) do
            assert.is_true(Database.commands[cmd])
        end
        assert.is_nil(Database.commands.ensure_indexes)
        assert.is_nil(Database.commands.ensure_collection)
        assert.is_nil(Database.commands.write)
    end)

    describe("find_and_modify", function()
        it("按白名单有序透传参数、附带 writeConcern 并将 bson.null 归一化为 nil", function()
            next_reply = {
                ok = 1,
                value = bson_null,
                lastErrorObject = { n = 0, updatedExisting = false },
            }
            local doc, meta = db_service:find_and_modify({}, "counters", {
                query = { _id = "seq" },
                update = { ["$inc"] = { value = 1 } },
                upsert = true,
                new = false,
                fields = { value = 1 },
                sort = { { "created_at", -1 }, { "_id", 1 } },
            })
            assert.is_nil(doc)
            assert.same({ n = 0, updatedExisting = false }, meta)

            assert.are.equal(1, #run_calls)
            local call = run_calls[1]
            assert.are.equal("findAndModify", call[1])
            assert.are.equal("counters", call[2])
            -- 检查有序拼装与 writeConcern
            local kv = {}
            for i = 3, call.n, 2 do
                kv[call[i]] = call[i + 1]
            end
            assert.same({ _id = "seq" }, kv.query)
            assert.same({ ["$inc"] = { value = 1 } }, kv.update)
            assert.is_true(kv.upsert)
            assert.is_false(kv.new)
            assert.same({ value = 1 }, kv.fields)
            assert.same(table.pack("created_at", -1, "_id", 1), kv.sort.__bson_ordered)
            assert.same({ w = "majority", j = true, wtimeout = 10000 }, kv.writeConcern)

            -- 命中文档时原样返回
            next_reply = {
                ok = 1,
                value = { _id = "seq", value = 10 },
                lastErrorObject = { n = 1, updatedExisting = true },
            }
            local updated, updated_meta = db_service:find_and_modify({}, "counters", {
                query = { _id = "seq" },
                update = { ["$inc"] = { value = 1 } },
                new = true,
            })
            assert.same({ _id = "seq", value = 10 }, updated)
            assert.same({ n = 1, updatedExisting = true }, updated_meta)

            -- remove 模式
            next_reply = { ok = 1, value = { _id = "job_1" } }
            local removed = db_service:find_and_modify({}, "jobs", {
                query = { status = "pending" },
                remove = true,
            })
            assert.same({ _id = "job_1" }, removed)
        end)

        it("校验非法选项组合并在出错时仅暴露错误码不泄漏 errmsg 原文", function()
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { query = {}, update = {}, bogus = true })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { update = { ["$set"] = { a = 1 } } })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { query = { _id = 1 } })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { query = { _id = 1 }, update = {}, remove = true })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { query = { _id = 1 }, remove = true, new = true })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "c", { query = { _id = 1 }, remove = true, upsert = true })
            end)

            next_reply = { ok = 0, code = 11000, errmsg = "E11000 duplicate secret_doc_text" }
            local ok, err = pcall(db_service.find_and_modify, db_service, {}, "c", {
                query = { _id = 1 },
                update = { ["$set"] = { a = 1 } },
            })
            assert.is_false(ok)
            assert.matches("code=11000", tostring(err))
            assert.is_nil(tostring(err):find("secret_doc_text", 1, true))
        end)

        it("校验 sort：允许单键 map、空表与有序数组，拒绝无序多键 map 与非法方向", function()
            next_reply = { ok = 1, value = { _id = "j1" } }
            db_service:find_and_modify({}, "jobs", {
                query = { status = "pending" },
                update = { ["$set"] = { status = "running" } },
                sort = { created_at = 1 },
            })
            local kv1 = {}
            for i = 3, run_calls[1].n, 2 do
                kv1[run_calls[1][i]] = run_calls[1][i + 1]
            end
            assert.same(table.pack("created_at", 1), kv1.sort.__bson_ordered)

            db_service:find_and_modify({}, "jobs", {
                query = { status = "pending" },
                update = { ["$set"] = { status = "running" } },
                sort = {},
            })
            local kv2 = {}
            for i = 3, run_calls[2].n, 2 do
                kv2[run_calls[2][i]] = run_calls[2][i + 1]
            end
            assert.same({}, kv2.sort)

            assert.has_error(function()
                db_service:find_and_modify({}, "jobs", {
                    query = { status = "pending" },
                    update = { ["$set"] = { status = "running" } },
                    sort = { priority = -1, created_at = 1 },
                })
            end)
            assert.has_error(function()
                db_service:find_and_modify({}, "jobs", {
                    query = { status = "pending" },
                    update = { ["$set"] = { status = "running" } },
                    sort = { priority = 2 },
                })
            end)
        end)
    end)

    describe("delete_one", function()
        it("校验非空 filter 并按 limit=1 写入删除命令", function()
            next_reply = { ok = 1, n = 1 }
            local count = db_service:delete_one({}, "sessions", { _id = "s1" })
            assert.are.equal(1, count)
            assert.are.equal(1, #run_calls)
            local call = run_calls[1]
            assert.are.equal("delete", call[1])
            assert.are.equal("sessions", call[2])
            assert.are.equal("deletes", call[3])
            assert.same({ q = { _id = "s1" }, limit = 1 }, call[4][1].__bson_encoded)
            assert.are.equal("writeConcern", call[5])
            assert.same({ w = "majority", j = true, wtimeout = 10000 }, call[6])

            assert.has_error(function() db_service:delete_one({}, "sessions", {}) end)
            assert.has_error(function() db_service:delete_one({}, "sessions", nil) end)
            assert.has_error(function() db_service:delete_one({}, "", { _id = 1 }) end)
        end)
    end)

    describe("delete_many", function()
        it("校验非空 filter 并按 limit=0 写入批量删除命令，且透传底层写失败", function()
            next_reply = { ok = 1, n = 5 }
            local count = db_service:delete_many({}, "history", { user_id = "u1" })
            assert.are.equal(5, count)
            assert.are.equal(1, #run_calls)
            local call = run_calls[1]
            assert.are.equal("delete", call[1])
            assert.are.equal("history", call[2])
            assert.are.equal("deletes", call[3])
            assert.same({ q = { user_id = "u1" }, limit = 0 }, call[4][1].__bson_encoded)
            assert.are.equal("writeConcern", call[5])
            assert.same({ w = "majority", j = true, wtimeout = 10000 }, call[6])

            assert.has_error(function() db_service:delete_many({}, "history", {}) end)
            assert.has_error(function() db_service:delete_many({}, "history", nil) end)
            assert.has_error(function() db_service:delete_many({}, "", { user_id = "u1" }) end)

            next_reply = { ok = 0, code = 91, errmsg = "ShutdownInProgress secret_payload" }
            local ok, err = pcall(db_service.delete_many, db_service, {}, "history", { user_id = "u1" })
            assert.is_false(ok)
            assert.matches("code=91", tostring(err))
            assert.is_nil(tostring(err):find("secret_payload", 1, true))
        end)
    end)

    describe("init 启动重试", function()
        local function with_init_scope(opts, fn)
            local now_ticks = opts.start_ticks or 100
            local sleeps = {}
            local logs = {}
            local connect_calls = 0
            local init_scope = Scope.new({
                ["database.base"] = false,
                ["log"] = false,
                ["etc.cfg"] = {
                    database = opts.database or {
                        host = "mongodb.default.svc",
                        port = 27017,
                        name = "demo_db",
                        password = "secret",
                    },
                },
                ["skynet.db.mongo"] = {
                    client = function(cfg)
                        connect_calls = connect_calls + 1
                        return opts.on_client(connect_calls, cfg)
                    end,
                },
                skynet = {
                    error = function(msg)
                        logs[#logs + 1] = tostring(msg)
                    end,
                    now = function()
                        return now_ticks
                    end,
                    sleep = function(ticks)
                        sleeps[#sleeps + 1] = ticks
                        now_ticks = now_ticks + ticks
                    end,
                },
            })
            local ok_run, err_run = pcall(function()
                local DbClass = require("database.base")
                fn(DbClass, {
                    sleeps = sleeps,
                    logs = logs,
                    get_connect_calls = function() return connect_calls end,
                })
            end)
            init_scope:restore()
            assert.is_true(ok_run, tostring(err_run))
        end

        it("前两次 mongo.client 抛错第三次成功时一次启动成功并记录已等待耗时，且不重试 ensure_collection", function()
            local fake_db = {
                runCommand = function()
                    return { ok = 1 }
                end,
            }
            with_init_scope({
                on_client = function(attempt)
                    if attempt <= 2 then
                        error("[Error: socket]", 0)
                    end
                    return {
                        getDB = function() return fake_db end,
                        disconnect = function() end,
                    }
                end,
            }, function(DbClass, env)
                local inst = DbClass:new()
                inst.initial_collection = "records"
                inst:init()

                assert.are.equal(3, env.get_connect_calls())
                assert.same({ 20, 40 }, env.sleeps)
                assert.are.equal(fake_db, inst.db)

                local joined = table.concat(env.logs, "\n")
                assert.matches("attempt=1 elapsed_ms=0 next_wait_ms=200", joined)
                assert.matches("attempt=2 elapsed_ms=200 next_wait_ms=400", joined)
                assert.matches("attempts=3 elapsed_ms=600", joined)
            end)

            -- ensure_collection 失败绝不触发 mongo.client 重试
            with_init_scope({
                on_client = function()
                    return {
                        getDB = function()
                            return {
                                runCommand = function()
                                    return { ok = 0, code = 13 }
                                end,
                            }
                        end,
                        disconnect = function() end,
                    }
                end,
            }, function(DbClass, env)
                local inst = DbClass:new()
                inst.initial_collection = "records"
                assert.error_matches(function()
                    inst:init()
                end, "无法创建数据库集合 records")
                assert.are.equal(1, env.get_connect_calls())
                assert.same({}, env.sleeps)
            end)
        end)

        it("持续失败超过 10 秒窗口后抛出最后一次错误并记录耗时", function()
            with_init_scope({
                on_client = function(attempt)
                    error("connect failed #" .. tostring(attempt), 0)
                end,
            }, function(DbClass, env)
                local inst = DbClass:new()
                local ok, err = pcall(inst.init, inst)
                assert.is_false(ok)
                assert.matches("connect failed #13", tostring(err))
                assert.are.equal(13, env.get_connect_calls())
                assert.same({ 20, 40, 80, 100, 100, 100, 100, 100, 100, 100, 100, 60 }, env.sleeps)

                local joined = table.concat(env.logs, "\n")
                assert.matches("重试窗口已耗尽", joined)
                assert.matches("attempts=13 elapsed_ms=10000", joined)
            end)
        end)

        it("密码缺失时立即 assert 不触发任何重试", function()
            with_init_scope({
                database = {
                    host = "mongodb.default.svc",
                    port = 27017,
                    name = "demo_db",
                    password = "",
                },
                on_client = function()
                    error("should not be called", 0)
                end,
            }, function(DbClass, env)
                local inst = DbClass:new()
                assert.error_matches(function()
                    inst:init()
                end, "数据库密码未配置")
                assert.are.equal(0, env.get_connect_calls())
                assert.same({}, env.sleeps)
            end)
        end)
    end)

    describe("store_fields 与 update_fields", function()
        it("store_fields 保持默认 upsert=true 兼容并支持显式关闭 upsert", function()
            next_reply = { ok = 1, n = 1, nModified = 1 }
            local packed = table.pack(db_service:store_fields({}, "records", { _id = "k1" }, { val = 2 }))
            assert.are.equal(1, packed.n)
            assert.are.equal(1, packed[1])
            assert.same({
                q = { _id = "k1" },
                u = { ["$set"] = { val = 2 } },
                upsert = true,
                multi = false,
            }, run_calls[1][4][1].__bson_encoded)

            db_service:store_fields({}, "records", { _id = "k1" }, { val = 3 }, { upsert = false })
            assert.same({
                q = { _id = "k1" },
                u = { ["$set"] = { val = 3 } },
                upsert = false,
                multi = false,
            }, run_calls[2][4][1].__bson_encoded)
        end)

        it("update_fields 默认 upsert=false 并返回 matched 与 modified", function()
            next_reply = { ok = 1, n = 0, nModified = 0 }
            local matched, modified = db_service:update_fields({}, "records", { _id = "k1", ver = 1 }, { ver = 2 })
            assert.are.equal(0, matched)
            assert.are.equal(0, modified)
            assert.same({
                q = { _id = "k1", ver = 1 },
                u = { ["$set"] = { ver = 2 } },
                upsert = false,
                multi = false,
            }, run_calls[1][4][1].__bson_encoded)

            next_reply = { ok = 1, n = 2, nModified = 2 }
            local m2, mod2 = db_service:update_fields(
                {},
                "records",
                { group = "a" },
                { active = false },
                { multi = true }
            )
            assert.are.equal(2, m2)
            assert.are.equal(2, mod2)
            assert.is_true(run_calls[2][4][1].__bson_encoded.multi)

            assert.has_error(function() db_service:update_fields({}, "records", {}, { a = 1 }) end)
            assert.has_error(function() db_service:update_fields({}, "records", { _id = 1 }, {}) end)
            assert.has_error(function()
                db_service:update_fields({}, "records", { _id = 1 }, { a = 1 }, { unknown = true })
            end)
        end)
    end)

    describe("find_one 与 find", function()
        it("兼容既有签名并支持 projection 以及 find 排序分页选项", function()
            next_find_one_row = { _id = "u1", name = "alice" }
            local row1 = db_service:find_one({}, "users", { _id = "u1" })
            assert.same(next_find_one_row, row1)
            assert.is_nil(find_one_calls[1].projection)

            local row2 = db_service:find_one({}, "users", { _id = "u1" }, { _id = 0, name = 1 })
            assert.same(next_find_one_row, row2)
            assert.same({ _id = 0, name = 1 }, find_one_calls[2].projection)

            next_find_rows = { { name = "alice" }, { name = "bob" } }
            -- 兼容旧签名（无第 4 参数）
            assert.same(next_find_rows, db_service:find({}, "users", { active = true }))
            assert.is_nil(find_calls[1].projection)

            -- 直接传入投影表
            assert.same(next_find_rows, db_service:find({}, "users", { active = true }, { _id = 0, name = 1 }))
            assert.same({ _id = 0, name = 1 }, find_calls[2].projection)

            -- 传入选项表（projection + ordered sort + skip + limit）
            db_service:find({}, "users", { active = true }, {
                projection = { name = 1 },
                sort = { { "score", -1 }, { "_id", 1 } },
                skip = 5,
                limit = 20,
            })
            assert.same({ name = 1 }, find_calls[3].projection)
            assert.same(table.pack("score", -1, "_id", 1), find_calls[3].sort.__bson_ordered)
            assert.are.equal(5, find_calls[3].skip)
            assert.are.equal(20, find_calls[3].limit)

            assert.has_error(function()
                db_service:find({}, "users", {}, { limit = -1 })
            end)
            assert.has_error(function()
                db_service:find({}, "users", {}, { skip = 1.5 })
            end)
        end)

        it("校验 find 的 sort：支持单键 map、空表与有序数组，拒绝无序多键 map 与混用表", function()
            next_find_rows = { { _id = "u1" } }

            db_service:find({}, "users", {}, { sort = { score = -1 } })
            assert.same(table.pack("score", -1), find_calls[1].sort.__bson_ordered)

            db_service:find({}, "users", {}, { sort = {} })
            assert.same({}, find_calls[2].sort)

            db_service:find({}, "users", {}, { sort = { { score = -1 }, "_id" } })
            assert.same(table.pack("score", -1, "_id", 1), find_calls[3].sort.__bson_ordered)

            assert.has_error(function()
                db_service:find({}, "users", {}, { sort = { score = -1, _id = 1 } })
            end)
            assert.has_error(function()
                db_service:find({}, "users", {}, { sort = { score = 0 } })
            end)
            assert.has_error(function()
                db_service:find({}, "users", {}, { sort = { { "score", -1 }, _id = 1 } })
            end)
        end)
    end)

    describe("ensure_indexes", function()
        it("使用 bson.encode_order 构建确定性复合索引并支持 unique、sparse、TTL 与 writeConcern", function()
            next_reply = { ok = 1, numIndexesAfter = 4 }
            db_service:ensure_indexes("events", {
                {
                    keys = { { "tenant_id", 1 }, { "created_at", -1 } },
                    name = "tenant_created",
                    unique = true,
                    sparse = true,
                },
                {
                    { expire_at = 1 },
                    expireAfterSeconds = 0,
                },
                {
                    key = { code = 1 },
                    unique = true,
                },
            })

            assert.are.equal(1, #run_calls)
            local call = run_calls[1]
            assert.are.equal("createIndexes", call[1])
            assert.are.equal("events", call[2])
            assert.are.equal("indexes", call[3])
            local docs = call[4]
            assert.are.equal(3, #docs)

            assert.same(table.pack("tenant_id", 1, "created_at", -1), docs[1].key.__bson_ordered)
            assert.are.equal("tenant_created", docs[1].name)
            assert.is_true(docs[1].unique)
            assert.is_true(docs[1].sparse)

            assert.same(table.pack("expire_at", 1), docs[2].key.__bson_ordered)
            assert.are.equal("expire_at_1", docs[2].name)
            assert.are.equal(0, docs[2].expireAfterSeconds)

            assert.same(table.pack("code", 1), docs[3].key.__bson_ordered)
            assert.are.equal("code_1", docs[3].name)
            assert.is_true(docs[3].unique)

            assert.are.equal("writeConcern", call[5])
            assert.same({ w = "majority", j = true, wtimeout = 10000 }, call[6])
        end)

        it("拒绝无序多键 map、非法选项并在失败时仅暴露错误码", function()
            assert.has_error(function()
                db_service:ensure_indexes("events", {
                    { key = { a = 1, b = -1 } },
                })
            end)
            assert.has_error(function()
                db_service:ensure_indexes("events", {
                    { keys = { { "a", 1 }, { "a", -1 } } },
                })
            end)
            assert.has_error(function()
                db_service:ensure_indexes("events", {
                    { keys = { { "a", 1 } }, expireAfterSeconds = -1 },
                })
            end)
            assert.has_error(function()
                db_service:ensure_indexes("events", {
                    { keys = { { "a", 1 } }, unknown_opt = true },
                })
            end)
            assert.has_error(function()
                db_service:ensure_indexes("events", {})
            end)

            next_reply = { ok = 0, code = 85, errmsg = "IndexOptionsConflict private_detail" }
            local ok, err = pcall(db_service.ensure_indexes, db_service, "events", {
                { keys = { { "a", 1 } } },
            })
            assert.is_false(ok)
            assert.matches("code=85", tostring(err))
            assert.is_nil(tostring(err):find("private_detail", 1, true))
        end)

        it("支持 partialFilterExpression 部分唯一索引并拦截非法类型", function()
            db_service:ensure_indexes("players", {
                {
                    key = { { "name", 1 } },
                    name = "name_partial_unique",
                    unique = true,
                    partialFilterExpression = { name = { ["$type"] = "string" } },
                },
            })
            assert.are.equal(1, #run_calls)
            local docs = run_calls[1][4]
            assert.are.equal("name_partial_unique", docs[1].name)
            assert.is_true(docs[1].unique)
            assert.same({ name = { ["$type"] = "string" } }, docs[1].partialFilterExpression)

            assert.has_error(function()
                db_service:ensure_indexes("players", {
                    { key = { { "name", 1 } }, partialFilterExpression = {} },
                })
            end)
            assert.has_error(function()
                db_service:ensure_indexes("players", {
                    { key = { { "name", 1 } }, partialFilterExpression = "bad" },
                })
            end)
        end)

        it("托管于 Service 关闭时等待在途写入完成后再断开数据库连接", function()
            local base_error = require("base_error")
            local waiting = {}
            local disconnected = false
            local events = {}
            local svc_scope = Scope.new({
                ["service"] = false,
                ["log"] = false,
                ["hotfix"] = { install_debug_command = function() end },
                ["etc.cfg"] = {
                    database = { host = "127.0.0.1", port = 27017, name = "test_db", password = "secret" },
                    runtime = {},
                },
                ["skynet.db.mongo"] = {
                    client = function()
                        local fake_db = {
                            runCommand = function()
                                events[#events + 1] = "write_start"
                                coroutine.yield()
                                assert.is_false(disconnected, "在途写入完成前绝不能断开数据库连接")
                                events[#events + 1] = "write_end"
                                return { ok = 1, n = 1, nModified = 1 }
                            end,
                        }
                        return {
                            getDB = function() return fake_db end,
                            disconnect = function()
                                disconnected = true
                                events[#events + 1] = "disconnect"
                            end,
                        }
                    end,
                },
                ["database.base"] = false,
                skynet = {
                    error = function() end,
                    now = function() return 0 end,
                    sleep = function() end,
                    wait = function(co)
                        waiting[co] = true
                        coroutine.yield()
                    end,
                    wakeup = function(co)
                        if waiting[co] then
                            waiting[co] = nil
                            assert(coroutine.resume(co))
                        end
                    end,
                },
            })
            local ok_run, err_run = pcall(function()
                local svc_env = setmetatable({ SERVICE_NAME = "database" }, { __index = _ENV })
                local svc_path = assert(package.searchpath("service", package.path))
                package.loaded["service"] = assert(loadfile(svc_path, "t", svc_env))()
                local Service = require("service")
                local DbClass = require("database.base")
                local db_inst = DbClass:new()
                local runtime = Service:new(db_inst)

                assert.are.equal(base_error.succ, runtime:invoke({ source = 9 }, "init", {}))

                local write_code, write_res
                local write_co = coroutine.create(function()
                    write_code, write_res = runtime:invoke(
                        { source = 8 },
                        "update_fields",
                        "players",
                        { player_id = "p1" },
                        { ["$set"] = { gold = 99 } }
                    )
                end)
                assert.is_true(coroutine.resume(write_co))
                assert.are.equal(1, runtime.active_commands)

                local close_code, close_ok
                local close_co = coroutine.create(function()
                    close_code, close_ok = runtime:invoke({ source = 9 }, "close")
                end)
                assert.is_true(coroutine.resume(close_co))
                -- 关闭开始后立即拒绝新写入，但绝不提前断开已有连接。
                assert.is_false(disconnected)
                assert.is_not_nil(db_inst.client)
                assert.are.equal(
                    base_error.invalid_command,
                    runtime:invoke({ source = 8 }, "find_one", "players", { player_id = "p1" })
                )

                -- 在途写入完成后才调用 Database:close() 断开连接。
                assert.is_true(coroutine.resume(write_co))
                assert.are.equal(base_error.succ, write_code)
                assert.are.equal(1, write_res)
                assert.are.equal(base_error.succ, close_code)
                assert.is_true(close_ok)
                assert.is_true(disconnected)
                assert.is_nil(db_inst.client)
                assert.same({ "write_start", "write_end", "disconnect" }, events)
            end)
            svc_scope:restore()
            assert.is_true(ok_run, tostring(err_run))
        end)

        it("find 与 find_page 异常退出必定释放游标，find_page 不污染调用方 filter 且支持 nil/已有 $expr（B-11）", function()
            -- 1. collect / find 中途抛错必须经 <close> 调用 cursor:close()
            local closed_collect = 0
            local bad_cursor = {
                step = 0,
                hasNext = function(self)
                    self.step = self.step + 1
                    if self.step == 2 then
                        error("getMore failed", 0)
                    end
                    return true
                end,
                next = function() return { _id = 1 } end,
                close = function() closed_collect = closed_collect + 1 end,
            }
            assert.error_matches(function()
                Database.collect(bad_cursor)
            end, "getMore failed")
            assert.are.equal(1, closed_collect)

            -- 2. find_page 不修改调用方传入的 filter，支持 nil filter 与已有 $expr 保留，并在异常路径关闭游标
            local closed_page = 0
            local captured_queries = {}
            local throw_on_next = false
            local page_db = Database:new()
            page_db.db = {
                getCollection = function()
                    return {
                        find = function(_, q)
                            captured_queries[#captured_queries + 1] = q
                            local idx = 0
                            local items = { { _id = 10 }, { _id = 11 } }
                            local cursor = {}
                            function cursor:sort() return self end

                            function cursor:limit() return self end

                            function cursor:hasNext()
                                if throw_on_next and idx == 1 then
                                    error("page boom", 0)
                                end
                                return idx < #items
                            end

                            function cursor:next()
                                idx = idx + 1
                                return items[idx]
                            end

                            function cursor:close()
                                closed_page = closed_page + 1
                            end

                            return cursor
                        end,
                    }
                end,
            }

            local caller_filter = { status = "pending" }
            local p1 = page_db:find_page({}, "jobs", caller_filter, 9)
            assert.are.equal(2, #p1.rows)
            -- 调用方 filter 绝不被注入 $expr 污染
            assert.same({ status = "pending" }, caller_filter)
            assert.is_not_nil(captured_queries[1]["$expr"])
            assert.are.equal(1, closed_page)

            -- filter = nil 且 after ~= nil 不崩
            local p2 = page_db:find_page({}, "jobs", nil, 10)
            assert.are.equal(2, #p2.rows)
            assert.is_not_nil(captured_queries[2]["$expr"])
            assert.are.equal(2, closed_page)

            -- 已有 $expr 时不覆盖原条件，组合到 $and
            local expr_filter = { ["$expr"] = { ["$eq"] = { "$a", "$b" } } }
            page_db:find_page({}, "jobs", expr_filter, 10)
            assert.same({ ["$expr"] = { ["$eq"] = { "$a", "$b" } } }, expr_filter)
            assert.is_table(captured_queries[3]["$and"])
            assert.are.equal(2, #captured_queries[3]["$and"])
            assert.are.equal(3, closed_page)

            -- 中途抛错仍释放游标
            throw_on_next = true
            assert.error_matches(function()
                page_db:find_page({}, "jobs", { status = "pending" }, 10)
            end, "page boom")
            assert.are.equal(4, closed_page)

            -- 3. 字段名与选项名冲突时使用 { projection = { limit = 1 } } 无歧义透传投影
            db_service:find({}, "quotas", { uid = "u1" }, { projection = { limit = 1 } })
            assert.same({ limit = 1 }, find_calls[#find_calls].projection)
        end)
    end)

    describe("副本集切主自动重置连接（SB-007）", function()
        it("拦截全部非主错误码（命令/写关注/写错误及子类直调）并调用 changehost，忽略普通错误且不误关已重建的新主连接", function()
            local sock_1 = { 101 }
            local sock_2 = { 202 }
            local changehost_calls = {}
            local fake_channel = {
                __sock = sock_1,
                changehost = function(self, host, port)
                    changehost_calls[#changehost_calls + 1] = { host = host, port = port, sock = self.__sock }
                    self.__sock = false
                end,
            }
            local queued_reply = { ok = 1, n = 1 }
            local on_run_command = nil
            local fake_db = {
                runCommand = function(_, ...)
                    if on_run_command then
                        return on_run_command(...)
                    end
                    return queued_reply
                end,
            }
            local fake_client = {
                host = "mongo1",
                port = 27017,
                __sock = fake_channel,
                getDB = function()
                    return fake_db
                end,
                disconnect = function()
                    fake_channel.__sock = false
                end,
            }

            local failover_scope = Scope.new({
                ["database.base"] = false,
                ["log"] = false,
                ["etc.cfg"] = {
                    database = { host = "mongo1", port = 27017, name = "test_db", password = "secret" },
                    runtime = {},
                },
                ["skynet.db.mongo"] = {
                    client = function()
                        return fake_client
                    end,
                },
                skynet = {
                    now = function() return 0 end,
                    sleep = function() end,
                    error = function() end,
                },
            })
            local ok_run, err_run = pcall(function()
                local DbClass = require("database.base")
                local inst = DbClass:new()
                inst:init()

                -- 1. 全部 8 个 SDAM 非主/切主/停机错误码均触发 changehost 重置
                for _, code in ipairs({ 91, 189, 10058, 10107, 11600, 11602, 13435, 13436 }) do
                    fake_channel.__sock = { code }
                    queued_reply = { ok = 0, code = code, errmsg = "not primary" }
                    local before = #changehost_calls
                    inst.db:runCommand("update", "players")
                    assert.are.equal(before + 1, #changehost_calls)
                    assert.is_false(fake_channel.__sock)
                    assert.are.equal("mongo1", changehost_calls[#changehost_calls].host)
                    assert.are.equal(27017, changehost_calls[#changehost_calls].port)
                end

                -- 2. writeConcernError 与 writeErrors 中的非主错误码同样触发重置
                fake_channel.__sock = { 301 }
                queued_reply = { ok = 1, n = 0, writeConcernError = { code = 11602, errmsg = "step down" } }
                local before_wc = #changehost_calls
                inst.db:runCommand("update", "players")
                assert.are.equal(before_wc + 1, #changehost_calls)
                assert.is_false(fake_channel.__sock)

                fake_channel.__sock = { 302 }
                queued_reply = { ok = 1, n = 0, writeErrors = { { code = 10107, errmsg = "not master" } } }
                local before_we = #changehost_calls
                inst.db:runCommand("insert", "players")
                assert.are.equal(before_we + 1, #changehost_calls)
                assert.is_false(fake_channel.__sock)

                -- 3. 正常响应与非切主业务错误（如 E11000 / 2）绝不重置连接
                fake_channel.__sock = sock_1
                local before_keep = #changehost_calls
                queued_reply = { ok = 1, n = 1 }
                inst.db:runCommand("find", "players")
                queued_reply = { ok = 0, code = 11000, errmsg = "duplicate key" }
                inst.db:runCommand("insert", "players")
                queued_reply = { ok = 0, code = 2, errmsg = "bad value" }
                inst.db:runCommand("update", "players")
                assert.are.equal(before_keep, #changehost_calls)
                assert.are.equal(sock_1, fake_channel.__sock)

                -- 4. 并发在途保护：coA 与 coB 同在 sock_1 发出请求；coA 先收到 10107 重置 sock_1，
                --    随后已重连到新主 sock_2；coB 迟到收到旧连接 10107 绝不误关 sock_2
                fake_channel.__sock = sock_1
                local before_conc = #changehost_calls
                on_run_command = function()
                    coroutine.yield("waiting_reply")
                    return { ok = 0, code = 10107, errmsg = "not master" }
                end
                local co_a = coroutine.create(function()
                    return inst.db:runCommand("findAndModify", "counters")
                end)
                local co_b = coroutine.create(function()
                    return inst.db:runCommand("findAndModify", "counters")
                end)
                assert.is_true(coroutine.resume(co_a))
                assert.is_true(coroutine.resume(co_b))

                -- coA 先恢复：重置 sock_1
                assert.is_true(coroutine.resume(co_a))
                assert.are.equal(before_conc + 1, #changehost_calls)
                assert.is_false(fake_channel.__sock)

                -- 模拟下一次请求已完成重连至新主 sock_2
                fake_channel.__sock = sock_2
                fake_client.host = "mongo2"

                -- coB 随后携带旧连接 10107 恢复：绝不误关 sock_2
                assert.is_true(coroutine.resume(co_b))
                assert.are.equal(before_conc + 1, #changehost_calls)
                assert.are.equal(sock_2, fake_channel.__sock)

                -- 5. 调用前连接处于断开态（sock_before == false），调用内新建连接立刻收到 10107 时仍须重置
                fake_channel.__sock = false
                local sock_3 = { 303 }
                on_run_command = function()
                    fake_channel.__sock = sock_3
                    return { ok = 0, code = 10107, errmsg = "not master" }
                end
                inst.db:runCommand("hello")
                assert.are.equal(before_conc + 2, #changehost_calls)
                assert.is_false(fake_channel.__sock)
                on_run_command = nil

                -- 6. 经 backup 切换后 socketchannel.__host 已指向新节点但 client.host 仍滞留旧地址时，
                --    重置连接优先使用 channel.__host/__port，避免再次切回已宕机的旧节点
                fake_client.host = "mongo1"
                fake_client.port = 27017
                fake_channel.__host = "mongo2"
                fake_channel.__port = 27018
                fake_channel.__sock = { 304 }
                queued_reply = { ok = 0, code = 10107, errmsg = "not primary" }
                inst.db:runCommand("update", "players")
                assert.are.equal(before_conc + 3, #changehost_calls)
                assert.are.equal("mongo2", changehost_calls[#changehost_calls].host)
                assert.are.equal(27018, changehost_calls[#changehost_calls].port)
                assert.is_false(fake_channel.__sock)
            end)
            failover_scope:restore()
            assert.is_true(ok_run, tostring(err_run))
        end)
    end)
end)
