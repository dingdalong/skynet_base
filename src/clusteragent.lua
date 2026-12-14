local skynet = require("skynet")
local socket = require("skynet.socket")
local config = require("etc.cfg")
-- 统一大小包发送优先级，避免 >32 KiB 跨节点大响应被小包插队乱序或饿死。
socket.lwrite = socket.write

local cluster_config = config.cluster or {}
local auth = cluster_config.auth
assert(auth == "none" or auth == "allowlist", "服务器配置 cluster.auth 必须是 none 或 allowlist")

if auth == "none" then
    assert(cluster_config.exposed == nil, "服务器配置 cluster.auth 为 none 时禁止配置 cluster.exposed")
    assert(loadfile(config.runtime.skynet_root .. "service/clusteragent.lua"))(...)
    return
end

local remote = setmetatable({}, { __index = skynet })
local exposed = cluster_config.exposed or {}

local function authorize(address, message, size)
    local ok, command = pcall(skynet.unpack, message, size)
    if not ok then
        if message ~= nil then
            pcall(skynet.trash, message, size)
        end
        error(command, 0)
    end
    if command ~= nil then
        for name, rule in pairs(exposed) do
            local commands = rule.commands
            if address == skynet.localname(name) and commands and commands[command] then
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
