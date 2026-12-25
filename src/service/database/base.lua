local skynet = require("skynet")
local class = require("class")
local mongo = require("skynet.db.mongo")
local bson = require("bson")
local log = require("log")

local WRITE_CONCERN = { w = "majority", j = true, wtimeout = 10000 }
local CONNECT_RETRY_WINDOW_TICKS = 1000
local CONNECT_RETRY_INITIAL_DELAY_TICKS = 20
local CONNECT_RETRY_MAX_DELAY_TICKS = 100

---MongoDB SDAM 非主节点 / 切主 / 停机错误码：命中后立即关闭当前底层 socket（保留副本集备份列表），
---使下一次请求触发 `socketchannel` 重连与 `mongo_auth` 的 `ismaster` 寻主（SB-007）。
local NOT_PRIMARY_CODES = {
    [91] = true,    -- ShutdownInProgress
    [189] = true,   -- PrimarySteppedDown
    [10058] = true, -- LegacyNotPrimary
    [10107] = true, -- NotWritablePrimary / NotMaster
    [11600] = true, -- InterruptedAtShutdown
    [11602] = true, -- InterruptedDueToReplStateChange
    [13435] = true, -- NotPrimaryNoSecondaryOk
    [13436] = true, -- NotPrimaryOrSecondary
}

local FIND_OPTION_KEYS = {
    projection = "table",
    sort = "table",
    limit = "number",
    skip = "number",
}

local UPDATE_OPTION_KEYS = {
    upsert = "boolean",
    multi = "boolean",
}

local FIND_AND_MODIFY_KEYS = {
    query = "table",
    sort = "table",
    remove = "boolean",
    update = "table",
    new = "boolean",
    fields = "table",
    upsert = "boolean",
}

local FIND_AND_MODIFY_ORDER = {
    "query",
    "sort",
    "remove",
    "update",
    "new",
    "fields",
    "upsert",
}

local INDEX_OPTION_KEYS = {
    key = true,
    keys = true,
    name = true,
    unique = true,
    sparse = true,
    expireAfterSeconds = true,
    partialFilterExpression = true,
}

---@class database.FindOptions
---@field projection table? 返回字段投影
---@field sort table? 排序条件（单键 map 或有序键数组）
---@field limit integer? 最大返回条数
---@field skip integer? 跳过条数

---@class database.UpdateOptions
---@field upsert boolean? 未命中时是否插入
---@field multi boolean? 是否更新全部匹配文档

---@class database.FindAndModifyOptions
---@field query table 查询条件
---@field update table? 更新操作（与 `remove` 二选一）
---@field remove boolean? 是否删除匹配文档（与 `update` 二选一）
---@field upsert boolean? 未命中时是否插入
---@field new boolean? 是否返回更新后的文档
---@field sort table? 排序条件（单键 map 或有序键数组）
---@field fields table? 返回字段投影

---@class database.IndexSpec
---@field keys table[]? 有序索引键列表（元素为 `{ "field", 1 }`、`{ field = 1 }` 或 `"field"`）
---@field key table? 单键 map 或有序键数组（多键无序 map 会被拒绝）
---@field name string? 索引名称（缺省时按字段与方向拼接）
---@field unique boolean? 是否唯一索引
---@field sparse boolean? 是否稀疏索引
---@field expireAfterSeconds integer? TTL 过期秒数（非负整数）
---@field partialFilterExpression table? 部分索引过滤条件（非空 table）

---@class database.Base
---@field new fun(self: database.Base): database.Base
---@field client table? 节点独占的 MongoDB 客户端
---@field db table? 当前业务库
---@field initial_collection string? 节点启动时确保存在的可写集合名（可选）
local Database = class()

Database.initial_collection = nil

Database.commands = {
    find = true,
    find_one = true,
    insert = true,
    find_page = true,
    replace_one = true,
    store_fields = true,
    update_fields = true,
    delete_one = true,
    delete_many = true,
    find_and_modify = true,
}

function Database:ctor()
    self.client = nil
    self.db = nil
end

---@param value any
---@return boolean
local function is_valid_index_dir(value)
    return value == 1 or value == -1 or (type(value) == "string" and value ~= "")
end

---@param entries table
---@return any[] flat_keys
---@return string[] name_parts
local function parse_ordered_key_list(entries)
    local flat_keys = {}
    local name_parts = {}
    local seen = {}
    for index = 1, #entries do
        local item = entries[index]
        local field, dir
        if type(item) == "string" then
            field, dir = item, 1
        elseif type(item) == "table" then
            if item[1] ~= nil then
                assert(item[3] == nil, "索引键二元组格式无效")
                field, dir = item[1], item[2]
            else
                local k, v = next(item)
                assert(k ~= nil and next(item, k) == nil, "复合索引的每一项只能包含一个键")
                field, dir = k, v
            end
        else
            error("索引键定义必须是 string 或 table")
        end
        assert(type(field) == "string" and field ~= "", "索引字段名必须是非空字符串")
        assert(is_valid_index_dir(dir), "索引排序方向无效: " .. field)
        assert(not seen[field], "索引包含重复字段: " .. field)
        seen[field] = true
        flat_keys[#flat_keys + 1] = field
        flat_keys[#flat_keys + 1] = dir
        name_parts[#name_parts + 1] = field .. "_" .. tostring(dir)
    end
    assert(#flat_keys > 0, "索引键不能为空")
    return flat_keys, name_parts
end

---@param spec table
---@return any[] flat_keys
---@return string[] name_parts
local function extract_index_keys(spec)
    assert(not (spec.keys ~= nil and spec.key ~= nil), "索引定义不能同时指定 key 和 keys")
    if spec.keys ~= nil then
        assert(type(spec.keys) == "table" and #spec.keys > 0, "索引 keys 必须是非空数组")
        return parse_ordered_key_list(spec.keys)
    end
    if spec.key ~= nil then
        assert(type(spec.key) == "table", "索引 key 必须是 table")
        if spec.key[1] ~= nil then
            return parse_ordered_key_list(spec.key)
        end
        local field, dir = next(spec.key)
        assert(field ~= nil, "索引 key 不能为空")
        -- Lua map 迭代顺序不确定，多键索引必须使用有序数组经 bson.encode_order 编码。
        assert(next(spec.key, field) == nil, "多键复合索引必须使用有序 keys 数组")
        return parse_ordered_key_list({ { field, dir } })
    end
    assert(#spec > 0, "索引定义缺少键字段")
    return parse_ordered_key_list(spec)
end

---@param sort_spec table
---@return any
local function encode_sort_spec(sort_spec)
    assert(type(sort_spec) == "table", "sort 必须是 table")
    if sort_spec[1] ~= nil then
        local count = #sort_spec
        for key in pairs(sort_spec) do
            assert(
                type(key) == "number" and key % 1 == 0 and key >= 1 and key <= count,
                "有序排序数组不能混用非数组键"
            )
        end
        local flat_keys = parse_ordered_key_list(sort_spec)
        return bson.encode_order(table.unpack(flat_keys))
    end
    local field, dir = next(sort_spec)
    if field == nil then
        return {}
    end
    -- Lua map 迭代顺序不确定，多键排序必须使用有序数组经 bson.encode_order 编码。
    assert(next(sort_spec, field) == nil, "多键排序必须使用有序数组")
    local flat_keys = parse_ordered_key_list({ { field, dir } })
    return bson.encode_order(table.unpack(flat_keys))
end

---@param tbl table
---@return boolean
local function is_find_options(tbl)
    local has_key = false
    for key, value in pairs(tbl) do
        has_key = true
        local expected = FIND_OPTION_KEYS[key]
        if not expected or type(value) ~= expected then
            return false
        end
    end
    return has_key
end

-- 已有集合可能配置了校验器；同名视图不能作为可写集合使用。
---@param db table
---@param name string
function Database:ensure_collection(db, name)
    local reply = db:runCommand("create", name, "writeConcern", WRITE_CONCERN)
    if reply.code == 48 then
        local info = db:runCommand("listCollections", 1, "filter", { name = name, type = "collection" })
        assert(info.ok == 1 and info.cursor.firstBatch[1], "已有命名空间不是可写集合 " .. name)
        return
    end
    assert(reply.ok == 1 and not reply.writeConcernError, "无法创建数据库集合 " .. name)
end

---保护方法（不对外暴露为 RPC 命令）：按确定性字段顺序创建集合索引。
---@param collection string
---@param indexes database.IndexSpec[]
---@return table
function Database:ensure_indexes(collection, indexes)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(indexes) == "table" and #indexes > 0, "索引列表必须是非空数组")

    local index_docs = {}
    for index = 1, #indexes do
        local spec = indexes[index]
        assert(type(spec) == "table", "索引定义必须是 table")
        for key in pairs(spec) do
            if type(key) == "string" then
                assert(INDEX_OPTION_KEYS[key], "未知的索引选项: " .. key)
            elseif type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #spec then
                error("索引定义包含非法键: " .. tostring(key))
            end
        end

        local flat_keys, name_parts = extract_index_keys(spec)
        local doc = {
            key = bson.encode_order(table.unpack(flat_keys)),
            name = spec.name or table.concat(name_parts, "_"),
        }
        assert(type(doc.name) == "string" and doc.name ~= "", "索引名称必须是非空字符串")
        if spec.unique ~= nil then
            assert(type(spec.unique) == "boolean", "索引 unique 必须是 boolean")
            doc.unique = spec.unique
        end
        if spec.sparse ~= nil then
            assert(type(spec.sparse) == "boolean", "索引 sparse 必须是 boolean")
            doc.sparse = spec.sparse
        end
        if spec.expireAfterSeconds ~= nil then
            assert(
                type(spec.expireAfterSeconds) == "number"
                and spec.expireAfterSeconds % 1 == 0
                and spec.expireAfterSeconds >= 0,
                "索引 expireAfterSeconds 必须是非负整数"
            )
            doc.expireAfterSeconds = spec.expireAfterSeconds
        end
        if spec.partialFilterExpression ~= nil then
            assert(
                type(spec.partialFilterExpression) == "table" and next(spec.partialFilterExpression) ~= nil,
                "索引 partialFilterExpression 必须是非空 table"
            )
            doc.partialFilterExpression = spec.partialFilterExpression
        end
        index_docs[index] = doc
    end

    local reply = self.db:runCommand(
        "createIndexes",
        collection,
        "indexes",
        index_docs,
        "writeConcern",
        WRITE_CONCERN
    )
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    -- 与 write 保持一致，错误提示仅暴露错误码，避免泄漏文档内容。
    assert(
        reply.ok == 1 and not failure,
        "无法创建数据库索引 collection=" .. collection .. " code=" .. tostring((failure or reply).code)
    )
    return reply
end

---@param database table
---@return table
local function connect_with_retry(database)
    local started_ticks = skynet.now()
    local deadline_ticks = started_ticks + CONNECT_RETRY_WINDOW_TICKS
    local delay_ticks = CONNECT_RETRY_INITIAL_DELAY_TICKS
    local attempt = 0
    while true do
        attempt = attempt + 1
        local ok, client_or_err = pcall(mongo.client, database)
        if ok then
            if attempt > 1 then
                local elapsed_ms = math.max(0, (skynet.now() - started_ticks) * 10)
                log.info(
                    "database",
                    "init",
                    "连接重试成功 host=%s port=%s database=%s attempts=%d elapsed_ms=%d",
                    tostring(database.host),
                    tostring(database.port),
                    tostring(database.name),
                    attempt,
                    elapsed_ms
                )
            end
            return client_or_err
        end

        local now_ticks = skynet.now()
        local elapsed_ms = math.max(0, (now_ticks - started_ticks) * 10)
        local remaining_ticks = deadline_ticks - now_ticks
        if remaining_ticks <= 0 then
            log.warn(
                "database",
                "init",
                "连接失败且重试窗口已耗尽 host=%s port=%s database=%s attempts=%d elapsed_ms=%d err=%s",
                tostring(database.host),
                tostring(database.port),
                tostring(database.name),
                attempt,
                elapsed_ms,
                tostring(client_or_err)
            )
            error(client_or_err, 0)
        end

        local wait_ticks = math.min(delay_ticks, remaining_ticks)
        log.warn(
            "database",
            "init",
            "连接失败将重试 host=%s port=%s database=%s attempt=%d elapsed_ms=%d next_wait_ms=%d err=%s",
            tostring(database.host),
            tostring(database.port),
            tostring(database.name),
            attempt,
            elapsed_ms,
            wait_ticks * 10,
            tostring(client_or_err)
        )
        skynet.sleep(wait_ticks)
        delay_ticks = math.min(delay_ticks * 2, CONNECT_RETRY_MAX_DELAY_TICKS)
    end
end

---@param reply any
---@return integer?
local function extract_not_primary_code(reply)
    if type(reply) ~= "table" then
        return nil
    end
    if reply.ok ~= 1 and NOT_PRIMARY_CODES[reply.code] then
        return reply.code
    end
    local wc_err = reply.writeConcernError
    if type(wc_err) == "table" and NOT_PRIMARY_CODES[wc_err.code] then
        return wc_err.code
    end
    local write_errors = reply.writeErrors
    if type(write_errors) == "table" then
        for i = 1, #write_errors do
            local we = write_errors[i]
            if type(we) == "table" and NOT_PRIMARY_CODES[we.code] then
                return we.code
            end
        end
    end
    return nil
end

---若响应携带副本集切主/非主节点错误码，且底层通道仍指向本次请求时的同一 socket，
---通过 `socketchannel:changehost` 仅关闭当前 fd（不置 `__closed`，保留副本集 `backup` 名单），
---触发下次请求重连并经 `ismaster` 自动切到新主节点。
---@param reply any
---@param sock_before any
---@return boolean reset
function Database:_reset_if_not_primary(reply, sock_before)
    local code = extract_not_primary_code(reply)
    if code == nil then
        return false
    end
    local client = self.client
    local channel = type(client) == "table" and client.__sock or nil
    if type(channel) ~= "table" or type(channel.changehost) ~= "function" then
        return false
    end
    -- 若旧连接已被前序并发请求重置并建立新连接（channel.__sock ~= sock_before），绝不误关新主连接。
    if not channel.__sock or (sock_before and channel.__sock ~= sock_before) then
        return false
    end
    local host = channel.__host or client.host
    local port = channel.__port or client.port
    log.warn(
        "database",
        "not_primary",
        "检测到 MongoDB 非主节点响应，重置连接触发重新寻主 host=%s port=%s code=%d",
        tostring(host),
        tostring(port),
        code
    )
    pcall(channel.changehost, channel, host, port)
    return true
end

---在业务库实例上包裹 `runCommand`，统一覆盖基类与子类的全部读写命令（含游标 `find`/`findOne`）。
function Database:_install_primary_failover_guard()
    if type(self.db) ~= "table" or type(self.db.runCommand) ~= "function" then
        return
    end
    local orig_run_command = self.db.runCommand
    local service = self
    self.db.runCommand = function(db, ...)
        local client = service.client
        local channel = type(client) == "table" and client.__sock or nil
        local sock_before = type(channel) == "table" and channel.__sock or nil
        local reply = orig_run_command(db, ...)
        service:_reset_if_not_primary(reply, sock_before)
        return reply
    end
end

function Database:init()
    local database = require("etc.cfg").database
    assert(database.password and database.password ~= "", "数据库密码未配置")
    self.client = connect_with_retry(database)
    self.db = self.client:getDB(database.name)
    self:_install_primary_failover_guard()
    if self.initial_collection then
        self:ensure_collection(self.db, self.initial_collection)
    end
    log.info("database", "init", "已连接 host=%s port=%d database=%s", database.host, database.port, database.name)
end

function Database:close()
    if self.client then self.client:disconnect() end
    self.client, self.db = nil, nil
end

-- 驱动会用集合名回写 db。同名集合（例如 name）不能覆盖共享连接的字段。
local function get_collection(db, name)
    local previous = rawget(db, name)
    local collection = db:getCollection(name)
    db[name] = previous
    return collection
end

local CURSOR_GUARD_MT = {
    __close = function(guard)
        local cursor = guard.cursor
        if type(cursor) == "table" and type(cursor.close) == "function" then
            pcall(cursor.close, cursor)
        end
    end,
}

local function collect(cursor)
    local _cursor_guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _cursor_guard
    local documents = {}
    while cursor:hasNext() do documents[#documents + 1] = cursor:next() end
    return documents
end

Database.get_collection = get_collection
Database.collect = collect

---查询文档列表。第 4 参支持 `database.FindOptions`（含 `projection`/`sort`/`limit`/`skip`）或直接传投影表；
---若文档字段名恰好与选项名冲突（如仅投影 `{ limit = 1 }` / `{ skip = 1 }`），请显式使用 `{ projection = { limit = 1 } }`。
---@param _ base.CommandContext
---@param collection string
---@param filter table?
---@param opts_or_projection (database.FindOptions|table)?
---@return table[]
function Database:find(_, collection, filter, opts_or_projection)
    if opts_or_projection == nil then
        return collect(get_collection(self.db, collection):find(filter))
    end
    assert(type(opts_or_projection) == "table", "find 投影或选项必须是 table")
    if not is_find_options(opts_or_projection) then
        return collect(get_collection(self.db, collection):find(filter, opts_or_projection))
    end

    local cursor = get_collection(self.db, collection):find(filter, opts_or_projection.projection)
    if opts_or_projection.sort ~= nil then
        cursor:sort(encode_sort_spec(opts_or_projection.sort))
    end
    if opts_or_projection.skip ~= nil then
        assert(
            opts_or_projection.skip % 1 == 0 and opts_or_projection.skip >= 0,
            "find skip 必须是非负整数"
        )
        cursor:skip(opts_or_projection.skip)
    end
    if opts_or_projection.limit ~= nil then
        assert(
            opts_or_projection.limit % 1 == 0 and opts_or_projection.limit >= 0,
            "find limit 必须是非负整数"
        )
        cursor:limit(opts_or_projection.limit)
    end
    return collect(cursor)
end

---按 _id 续读，限制一次节点 RPC 携带的文档数量和大小。不修改调用方传入的 `filter` 表。
---@param _ base.CommandContext
---@param collection string
---@param filter table?
---@param after any
---@return { rows: table[], after: any }
function Database:find_page(_, collection, filter, after)
    local query
    if filter == nil then
        query = {}
    else
        assert(type(filter) == "table", "find_page filter 必须是 table 或 nil")
        query = table.copy(filter)
    end
    if after ~= nil then
        local after_expr = { ["$gt"] = { "$_id", { ["$literal"] = after } } }
        if query["$expr"] == nil then
            query["$expr"] = after_expr
        else
            query = {
                ["$and"] = {
                    query,
                    { ["$expr"] = after_expr },
                },
            }
        end
    end
    local cursor = get_collection(self.db, collection):find(query):sort({ _id = 1 }):limit(64)
    local _cursor_guard <close> = setmetatable({ cursor = cursor }, CURSOR_GUARD_MT)
    local _ = _cursor_guard
    local rows, bytes = {}, 0
    while cursor:hasNext() do
        local row = cursor:next()
        local size = #bson.encode(row)
        if #rows > 0 and bytes + size > 1024 * 1024 then
            return { rows = rows, after = rows[#rows]._id }
        end
        rows[#rows + 1], bytes = row, bytes + size
    end
    if #rows == 64 then return { rows = rows, after = rows[#rows]._id } end
    return { rows = rows }
end

---@param _ base.CommandContext
---@param collection string
---@param filter table?
---@param projection table?
---@return table?
function Database:find_one(_, collection, filter, projection)
    return get_collection(self.db, collection):findOne(filter, projection)
end

---仅在服务端确认写入日志后返回影响条数。命令错误和写入错误都交给 RPC 报告。
function Database:write(command, collection, field, entry)
    local reply = self.db:runCommand(command, collection, field, { bson.encode(entry) },
        "writeConcern", WRITE_CONCERN)
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    -- MongoDB 的错误详情可能含有文档原文，日志只记录错误码。
    assert(reply.ok == 1 and not failure, "数据库写入失败 code=" .. tostring((failure or reply).code))
    return reply.n, reply.nModified
end

function Database:insert(_, collection, document)
    local count = self:write("insert", collection, "documents", document)
    return count
end

function Database:replace_one(_, collection, filter, document)
    local count = self:write("update", collection, "updates", { q = filter, u = document, multi = false })
    return count
end

---@param opts database.UpdateOptions?
---@param default_upsert boolean
---@return boolean upsert
---@return boolean multi
local function parse_update_options(opts, default_upsert)
    local upsert = default_upsert
    local multi = false
    if opts ~= nil then
        assert(type(opts) == "table", "更新选项必须是 table")
        for key, value in pairs(opts) do
            local expected = UPDATE_OPTION_KEYS[key]
            assert(expected ~= nil, "未知的更新选项: " .. tostring(key))
            assert(type(value) == expected, "更新选项类型无效: " .. key)
        end
        local opt_upsert = opts.upsert
        if type(opt_upsert) == "boolean" then
            upsert = opt_upsert
        end
        local opt_multi = opts.multi
        if type(opt_multi) == "boolean" then
            multi = opt_multi
        end
    end
    return upsert, multi
end

---更新已知版本的字段（默认 `upsert = true`，可通过 `opts.upsert = false` 关闭插入）。
---@param _ base.CommandContext
---@param collection string
---@param key table
---@param fields table
---@param opts database.UpdateOptions?
---@return integer
function Database:store_fields(_, collection, key, fields, opts)
    local upsert, multi = parse_update_options(opts, true)
    local count = self:write("update", collection, "updates", {
        q = key,
        u = { ["$set"] = fields },
        upsert = upsert,
        multi = multi,
    })
    return count
end

---按条件更新字段（默认 `upsert = false`，适用于 CAS/条件更新，返回匹配数与实际修改数）。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@param fields table
---@param opts database.UpdateOptions?
---@return integer matched
---@return integer? modified
function Database:update_fields(_, collection, filter, fields, opts)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "update_fields 过滤条件必须是非空 table")
    assert(type(fields) == "table" and next(fields) ~= nil, "update_fields 更新字段必须是非空 table")
    local upsert, multi = parse_update_options(opts, false)
    return self:write("update", collection, "updates", {
        q = filter,
        u = { ["$set"] = fields },
        upsert = upsert,
        multi = multi,
    })
end

---按非空过滤条件删除最多一条文档。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@return integer
function Database:delete_one(_, collection, filter)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "delete_one 过滤条件必须是非空 table")
    local count = self:write("delete", collection, "deletes", { q = filter, limit = 1 })
    return count
end

---按非空过滤条件批量删除匹配文档。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@return integer
function Database:delete_many(_, collection, filter)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "delete_many 过滤条件必须是非空 table")
    local count = self:write("delete", collection, "deletes", { q = filter, limit = 0 })
    return count
end

---原子查找并修改/删除单条文档，将 MongoDB 返回的 `bson.null` 归一化为 `nil`。
---@param _ base.CommandContext
---@param collection string
---@param opts database.FindAndModifyOptions
---@return table? document
---@return table? last_error_object
function Database:find_and_modify(_, collection, opts)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(opts) == "table", "find_and_modify 参数必须是 table")
    for key, value in pairs(opts) do
        local expected = FIND_AND_MODIFY_KEYS[key]
        assert(expected ~= nil, "find_and_modify 包含未知选项: " .. tostring(key))
        assert(type(value) == expected, "find_and_modify 选项类型无效: " .. key)
    end
    assert(type(opts.query) == "table", "find_and_modify 缺少 query")
    local is_remove = opts.remove == true
    assert(is_remove or opts.update ~= nil, "find_and_modify 必须指定 update 或 remove")
    assert(not (is_remove and opts.update ~= nil), "find_and_modify 不能同时指定 remove 和 update")
    assert(not (is_remove and (opts.new == true or opts.upsert == true)), "find_and_modify remove 不能与 new/upsert 组合")

    ---@type any[]
    local cmd = { "findAndModify", collection }
    for _, key in ipairs(FIND_AND_MODIFY_ORDER) do
        local value = opts[key]
        if value ~= nil then
            cmd[#cmd + 1] = key
            cmd[#cmd + 1] = key == "sort" and encode_sort_spec(value) or value
        end
    end
    cmd[#cmd + 1] = "writeConcern"
    cmd[#cmd + 1] = WRITE_CONCERN

    local reply = self.db:runCommand(table.unpack(cmd))
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    -- 仅暴露错误码，禁止将可能包含文档原文的 errmsg 写入日志。
    assert(reply.ok == 1 and not failure, "数据库 findAndModify 失败 code=" .. tostring((failure or reply).code))

    local value = reply.value
    if value == bson.null then
        value = nil
    end
    return value, reply.lastErrorObject
end

return Database
