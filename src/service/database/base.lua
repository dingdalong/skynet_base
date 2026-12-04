local class = require("class")
local mongo = require("skynet.db.mongo")
local bson = require("bson")
local log = require("log")

---@class database.Base
---@field client table? 节点独占的 MongoDB 客户端
---@field db table? 当前业务库
---@field initial_collection string 节点启动时确保存在的可写集合名
local Database = class()

-- 应用库的默认集合：App Center 开通专属库时创建，应用节点启动时确认可写。平台节点在各自子类中覆盖。
Database.initial_collection = "_app_center"

Database.commands = {
    aggregate = "aggregate",
    find = "find",
    find_one = "find_one",
    insert = "insert",
    find_page = "find_page",
    replace_one = "replace_one",
    store_fields = "store_fields",
    append_once = "append_once",
}

function Database:ctor()
    self.client = nil
    self.db = nil
end

-- 已有集合可能配置了校验器；同名视图不能作为可写集合使用。
---@param db table
---@param name string
function Database:ensure_collection(db, name)
    local reply = db:runCommand("create", name, "writeConcern", { w = 1, j = true })
    if reply.code == 48 then
        local info = db:runCommand("listCollections", 1, "filter", { name = name, type = "collection" })
        assert(info.ok == 1 and info.cursor.firstBatch[1], "已有命名空间不是可写集合 " .. name)
        return
    end
    assert(reply.ok == 1 and not reply.writeConcernError, "无法创建数据库集合 " .. name)
end

function Database:init()
    local database = require("etc.cfg").database
    assert(database.password and database.password ~= "", "数据库密码未配置")
    self.client = mongo.client(database)
    self.db = self.client:getDB(database.name)
    self:ensure_collection(self.db, self.initial_collection)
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

local function collect(cursor)
    local documents = {}
    while cursor:hasNext() do documents[#documents + 1] = cursor:next() end
    return documents
end

function Database:find(_, collection, filter)
    return collect(get_collection(self.db, collection):find(filter))
end

function Database:aggregate(_, collection, pipeline)
    return collect(get_collection(self.db, collection):aggregate(pipeline))
end

---按 _id 续读，限制一次节点 RPC 携带的文档数量和大小。
function Database:find_page(_, collection, filter, after)
    if after ~= nil then filter["$expr"] = { ["$gt"] = { "$_id", { ["$literal"] = after } } } end
    local cursor = get_collection(self.db, collection):find(filter):sort({ _id = 1 }):limit(64)
    local rows, bytes = {}, 0
    while cursor:hasNext() do
        local row = cursor:next()
        local size = #bson.encode(row)
        if #rows > 0 and bytes + size > 1024 * 1024 then
            cursor:close()
            return { rows = rows, after = rows[#rows]._id }
        end
        rows[#rows + 1], bytes = row, bytes + size
    end
    if #rows == 64 then return { rows = rows, after = rows[#rows]._id } end
    return { rows = rows }
end

function Database:find_one(_, collection, filter)
    return get_collection(self.db, collection):findOne(filter)
end

---仅在服务端确认写入日志后返回影响条数。命令错误和写入错误都交给 RPC 报告。
function Database:write(command, collection, field, entry)
    local reply = self.db:runCommand(command, collection, field, { bson.encode(entry) },
        "writeConcern", { w = 1, j = true })
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    -- MongoDB 的错误详情可能含有文档原文，日志只记录错误码。
    assert(reply.ok == 1 and not failure, "数据库写入失败 code=" .. tostring((failure or reply).code))
    return reply.n
end

function Database:insert(_, collection, document)
    return self:write("insert", collection, "documents", document)
end

function Database:replace_one(_, collection, filter, document)
    return self:write("update", collection, "updates", { q = filter, u = document, multi = false })
end

---更新已知版本的字段。版本或归属不符时唯一主键会拒绝插入。
function Database:store_fields(_, collection, key, fields)
    return self:write("update", collection, "updates",
        { q = key, u = { ["$set"] = fields }, upsert = true })
end

---同一条记录可以重试，内容冲突由唯一主键拒绝。
function Database:append_once(_, collection, document)
    return self:write("update", collection, "updates",
        { q = document, u = { ["$setOnInsert"] = { schema_version = document.schema_version } }, upsert = true })
end

return Database
