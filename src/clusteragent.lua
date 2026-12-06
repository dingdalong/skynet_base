local skynet = require("skynet")
local socket = require("skynet.socket")
local config = require("etc.cfg")
-- 统一大小包发送优先级，避免 >32 KiB 跨节点大响应被小包插队乱序或饿死。
socket.lwrite = socket.write
local remote = setmetatable({}, { __index = skynet })
local exposed = (config.cluster and config.cluster.exposed) or {}

local function authorize(address, message, size)
    local command = skynet.unpack(message, size)
    for name, rule in pairs(exposed) do
        local commands = rule.commands
        if address == skynet.localname(name) and commands and commands[command] then
            return
        end
    end
    skynet.trash(message, size)
    error("拒绝未经授权的跨节点调用")
end

function remote.rawcall(address, protocol, message, size)
    authorize(address, message, size)
    return skynet.rawcall(address, protocol, message, size)
end

function remote.rawsend(address, protocol, message, size)
    authorize(address, message, size)
    return skynet.rawsend(address, protocol, message, size)
end

function remote.tracecall(tag, address, protocol, message, size)
    authorize(address, message, size)
    return skynet.tracecall(tag, address, protocol, message, size)
end

local environment = setmetatable({
    require = function(name)
        if name == "skynet" then return remote end
        return require(name)
    end
}, { __index = _ENV })
assert(loadfile(config.runtime.skynet_root .. "service/clusteragent.lua", "t", environment))(...)
