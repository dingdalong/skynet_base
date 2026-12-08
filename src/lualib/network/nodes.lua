local skynet = require("skynet")
local cluster = require("skynet.cluster")
local crypt = require("skynet.crypt")
local Nodes = {}

function Nodes.open(port)
    local cluster_config = assert(require("etc.cfg").cluster, "缺少集群配置")
    if cluster_config.peers and next(cluster_config.peers) then
        cluster.reload(cluster_config.peers)
    end
    local listen_port = port
    if listen_port == nil then
        listen_port = cluster_config.port
    end
    local bind_host = cluster_config.bind_host or "127.0.0.1"
    return skynet.call(skynet.uniqueservice("clusterd"), "lua", "listen", bind_host, listen_port)
end

function Nodes.key(create)
    local cluster_config = require("etc.cfg").cluster
    local path = assert(cluster_config and cluster_config.key_file, "缺少集群密钥文件路径")
    local file = io.open(path, "r")
    if file then
        local key = file:read("a")
        file:close()
        assert(#key == 64, "集群凭据无效")
        return key
    end
    assert(create, "缺少集群凭据")
    local key = crypt.hexencode(crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey() .. crypt.randomkey())
    file = assert(io.open(path .. ".tmp", "w"))
    assert(file:write(key))
    assert(file:close())
    assert(os.rename(path .. ".tmp", path))
    return key
end

---主动重置指定集群对端的长连接（用于 K8s Pod 重建后清除 conntrack 僵死 TCP 连接）。
---@param name string
---@param endpoint string?
---@return boolean
function Nodes.reconnect(name, endpoint)
    local target = endpoint
    if not target then
        local cluster_config = require("etc.cfg").cluster
        target = cluster_config and cluster_config.peers and cluster_config.peers[name]
    end
    if type(target) ~= "string" or target == "" then
        return false
    end
    local ok_s, sender = pcall(skynet.call, skynet.uniqueservice("clusterd"), "lua", "sender", name)
    if not ok_s or not sender then
        return false
    end
    return pcall(skynet.call, sender, "lua", "changenode", target)
end

function Nodes.application(id, endpoint, reset)
    local name = "app-" .. id
    cluster.reload({ [name] = endpoint })
    local sender = skynet.call(skynet.uniqueservice("clusterd"), "lua", "sender", name)
    if reset then
        skynet.call(sender, "lua", "changenode", endpoint)
    end
    return cluster.proxy(name, "@application")
end

return Nodes
