local lfs = require("lfs")
local pb = require("pb")
local pb_unsafe = require("pb.unsafe")

---@param schema_directory string
---@param entry string?
local function load_proto(schema_directory, entry)
    local protoc = require("protoc").new()
    protoc.include_imports = true
    protoc.paths = { schema_directory }
    protoc:loadfile(entry or "schema.proto")
end

local M = {}

---加载 protobuf schema，源码入口默认为 `schema.proto`。
---@param schema_directory string protobuf schema 目录
---@param entry string?
---@return true
function M.load(schema_directory, entry)
    pb_unsafe.use("local")
    assert(
        type(schema_directory) == "string" and schema_directory ~= "",
        "protobuf schema 目录不能为空"
    )
    if lfs.attributes(schema_directory, "mode") ~= "directory" then
        error("protobuf schema 目录不存在: " .. schema_directory, 2)
    end

    local loaded, load_error = pcall(load_proto, schema_directory, entry)
    if not loaded then
        error(string.format(
            "加载 protobuf schema 失败 dir=%s: %s",
            schema_directory,
            tostring(load_error)
        ), 0)
    end

    return true
end

---按消息类型编码 protobuf 数据。
---@param type_name string
---@param value table
---@return string
function M.encode(type_name, value)
    assert(type(type_name) == "string" and type_name ~= "", "protobuf 消息类型不能为空")
    assert(type(value) == "table", "protobuf 编码数据必须是 table")
    return pb.encode(type_name, value)
end

---按消息类型解码 protobuf 数据。
---@param type_name string
---@param data string
---@return table
function M.decode(type_name, data)
    assert(type(type_name) == "string" and type_name ~= "", "protobuf 消息类型不能为空")
    assert(type(data) == "string", "protobuf 解码数据必须是 string")
    return pb.decode(type_name, data)
end

---接入 main 持有的只读 schema，必须在 main 加载完成后执行。
function M.attach()
    assert(pb_unsafe.use("global"), "protobuf schema 尚未初始化")
end

return M
