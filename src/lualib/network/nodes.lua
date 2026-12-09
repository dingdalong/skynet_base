local skynet = require("skynet")
local cluster = require("skynet.cluster")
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

return Nodes
