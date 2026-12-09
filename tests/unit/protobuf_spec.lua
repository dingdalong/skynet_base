local lfs = require("lfs")
local pb = require("pb")
local protobuf = require("helper.protobuf")
local protoc = require("protoc")

local FIXTURE_PROTO_DIR = "tests/fixtures/protobuf"

---@return string
local function temporary_directory()
    local path = os.tmpname()
    os.remove(path)
    assert(lfs.mkdir(path))
    return path
end

---@param path string
---@param content string
local function write_file(path, content)
    local file = assert(io.open(path, "wb"))
    assert(file:write(content))
    file:close()
end

---@param directory string
local function remove_directory(directory)
    for entry in lfs.dir(directory) do
        if entry ~= "." and entry ~= ".." then
            os.remove(directory .. "/" .. entry)
        end
    end
    assert(lfs.rmdir(directory))
end

---@param directory string
---@param filename string
---@param content string
local function write_proto(directory, filename, content)
    write_file(directory .. "/" .. filename, content)
end

---@param type_name string
---@param data table
---@param expected table
local function assert_round_trip(type_name, data, expected)
    local encoded = protobuf.encode(type_name, data)
    local decoded = protobuf.decode(type_name, encoded)
    assert.same(expected, decoded)
end

describe("helper.protobuf", function()
    before_each(function()
        pb.clear()
        protoc.reload()
    end)

    it("加载测试夹具入口协议并完成编解码往返", function()
        assert.is_true(protobuf.load(FIXTURE_PROTO_DIR))
        assert_round_trip("example.Ping", {
            text = "你好",
            count = 7,
            tags = { "a" },
        }, {
            text = "你好",
            count = 7,
            tags = { "a" },
        })
    end)

    it("只加载入口声明的协议", function()
        local directory = temporary_directory()
        finally(function() remove_directory(directory) end)
        write_proto(
            directory,
            "schema.proto",
            'syntax = "proto3"; package protobuf_nested_test; message Root { string value = 1; }'
        )
        write_proto(directory, "unused.proto", "not protobuf")

        assert.is_true(protobuf.load(directory))
        assert_round_trip("protobuf_nested_test.Root", { value = "root" }, { value = "root" })
    end)

    it("拒绝缺失目录、文件路径和空目录", function()
        local missing = os.tmpname()
        os.remove(missing)
        local ok, err = pcall(protobuf.load, missing)
        assert.is_false(ok)
        assert.matches("目录不存在", tostring(err))

        ok, err = pcall(protobuf.load, FIXTURE_PROTO_DIR .. "/schema.proto")
        assert.is_false(ok)
        assert.matches("目录不存在", tostring(err))

        local directory = temporary_directory()
        finally(function() lfs.rmdir(directory) end)
        ok, err = pcall(protobuf.load, directory)
        assert.is_false(ok)
        assert.matches("schema%.proto", tostring(err))
    end)

    it("保留原生编解码错误", function()
        assert.is_true(protobuf.load(FIXTURE_PROTO_DIR))

        local ok, err = pcall(protobuf.encode, "example.Missing", {})
        assert.is_false(ok)
        assert.matches("does not exists", tostring(err))

        ok, err = pcall(protobuf.decode, "example.Ping", "\10\255")
        assert.is_false(ok)
        assert.matches("invalid bytes length", tostring(err))

        ok, err = pcall(protobuf.encode, "", {})
        assert.is_false(ok)
        assert.matches("消息类型不能为空", tostring(err))

        ok, err = pcall(protobuf.decode, "example.Ping", nil)
        assert.is_false(ok)
        assert.matches("必须是 string", tostring(err))
    end)
end)
