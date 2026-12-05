local protobuf = require("helper.protobuf")
local pb = require("pb")
local hashing = require("helper.hash")

---@class network.ProtocolEntry
---@field full_name string
---@field short_name string
---@field hash_prefix string

---@class network.Protocol
---@field app_id string?
---@field new fun(self: network.Protocol): network.Protocol
---@field hash_to_entry table<integer, network.ProtocolEntry>
---@field short_name_to_entry table<string, network.ProtocolEntry>
local M = require("class")()

function M:ctor()
    self.app_id = nil
    self.hash_to_entry = {}
    self.short_name_to_entry = {}
end

function M:init(app_id)
    self.app_id = app_id
    protobuf.attach()
    self.hash_to_entry = {}
    self.short_name_to_entry = {}

    for full_name, short_name, protobuf_type in pb.types() do
        if protobuf_type == "message" then
            local normalized_name = full_name:gsub("^%.", "")
            local hash = hashing.fnv1a32(normalized_name)
            local existing_hash = self.hash_to_entry[hash]
            assert(
                not existing_hash or existing_hash.full_name == normalized_name,
                string.format(
                    "protobuf 消息哈希冲突: %s 和 %s",
                    existing_hash and existing_hash.full_name or "",
                    normalized_name
                )
            )

            local existing_short = self.short_name_to_entry[short_name]
            assert(
                not existing_short or existing_short.full_name == normalized_name,
                string.format(
                    "protobuf 短消息名冲突: %s 和 %s 都使用 %s",
                    existing_short and existing_short.full_name or "",
                    normalized_name,
                    short_name
                )
            )

            local entry = {
                full_name = normalized_name,
                short_name = short_name,
                hash_prefix = string.pack(">I4", hash),
            }
            self.hash_to_entry[hash] = entry
            self.short_name_to_entry[short_name] = entry
        end
    end
end

---校验当前应用的对外消息命名和请求响应配对。
function M:validate()
    local prefix = self.app_id:gsub("^%l", string.upper):gsub("%-(%w)", string.upper)
    for name in pairs(self.short_name_to_entry) do
        local suffix = name:sub(-3)
        if suffix == "Req" or suffix == "Res" or suffix == "Ntf" then
            assert(name:sub(1, #prefix) == prefix, "协议缺少应用前缀: " .. name)
            if suffix ~= "Ntf" then
                local peer = name:sub(1, -4) .. (suffix == "Req" and "Res" or "Req")
                assert(self.short_name_to_entry[peer], "协议缺少配对消息: " .. peer)
            end
        end
    end
end

---@param name string
---@param args table
---@return string
function M:encode_body(name, args)
    local entry = self.short_name_to_entry[name]
    assert(entry, "未知 protobuf 消息类型: " .. tostring(name))
    return entry.hash_prefix .. protobuf.encode(entry.full_name, args)
end

---按当前应用的类型表解码消息体。
---@param data string
---@param suffix string
---@return string message_name
---@return table args
function M:decode_body(data, suffix)
    local type_hash, offset = string.unpack(">I4", data)
    local entry = self.hash_to_entry[type_hash]
    assert(entry, "未知 protobuf 消息哈希: " .. tostring(type_hash))
    assert(entry.short_name:sub(-3) == suffix, "无效的业务消息方向")
    return entry.short_name, protobuf.decode(entry.full_name, data:sub(offset))
end

return M
