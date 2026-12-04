local skynet = require("skynet")
local config = require("etc.cfg")
local remote = setmetatable({}, { __index = skynet })
local exposed = (config.cluster and config.cluster.exposed) or {}

local function authorize(address, message, size)
    local args = table.pack(skynet.unpack(message, size))
    for name, rule in pairs(exposed) do
        local commands = rule.commands
        if address == skynet.localname(name) and commands and commands[args[1]] then
            if not rule.require_app_key
                or (config.application and config.application.key and args[args.n] == config.application.key) then
                return
            end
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
