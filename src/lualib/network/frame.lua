local cjson = require("cjson")

local WIRE_CONFIG_PATH = "../../common/proto/wire.json"

---@class network.WireLimits
---@field max_frame_bytes integer
---@field fragment_chunk_bytes integer
---@field max_message_bytes integer

local cached_limits = nil

local Frame = {
    request = 1,
    response = 2,
    notification = 3,
    routing_error = 4,
    fragment = 5,
    reserved_apps = {
        ["app-center"] = true,
        ["user-management"] = true,
    },
}

---按需加载并缓存共享传输上限，模块顶层不执行文件 I/O 以满足热修规范。
---@return network.WireLimits
function Frame.limits()
    if cached_limits then
        return cached_limits
    end
    local file = assert(io.open(WIRE_CONFIG_PATH, "rb"), "无法读取共享传输上限配置: " .. WIRE_CONFIG_PATH)
    local raw = file:read("*a")
    file:close()
    local cfg = assert(cjson.decode(raw), "无效的共享传输上限配置")
    local max_frame = assert(math.tointeger(cfg.max_frame_bytes), "max_frame_bytes 必须是整数")
    local chunk = assert(math.tointeger(cfg.fragment_chunk_bytes), "fragment_chunk_bytes 必须是整数")
    local max_message = assert(math.tointeger(cfg.max_message_bytes), "max_message_bytes 必须是整数")
    assert(chunk > 0 and chunk + 9 <= max_frame, "分片大小加 9 字节头不能超过单帧上限")
    assert(max_message >= max_frame and max_message <= 16 * 1024 * 1024, "整包上限无效")
    cached_limits = {
        max_frame_bytes = max_frame,
        fragment_chunk_bytes = chunk,
        max_message_bytes = max_message,
    }
    return cached_limits
end

function Frame.is_reserved_app(id)
    return Frame.reserved_apps[id] == true
end

function Frame.valid_app(id)
    return type(id) == "string" and #id <= 63 and id:match("^[a-z][a-z0-9%-]*$") ~= nil
        and not id:find("--", 1, true) and id:sub(-1) ~= "-"
end

local function validate(kind, id, app)
    assert(Frame.valid_app(app), "无效应用 ID")
    assert(math.type(kind) == "integer" and kind >= Frame.request and kind <= Frame.routing_error, "无效帧类别")
    assert(math.type(id) == "integer" and id >= 0 and id <= 0xffffffff
        and (id == 0) == (kind == Frame.notification), "无效消息 ID")
end

function Frame.pack(kind, id, app, data)
    validate(kind, id, app)
    return string.pack(">BI4s1", kind, id, app) .. data
end

function Frame.unpack(data)
    assert(type(data) == "string", "无效消息帧")
    local kind, id, app, pos = string.unpack(">BI4s1", data)
    validate(kind, id, app)
    return kind, id, app, data:sub(pos)
end

return Frame
