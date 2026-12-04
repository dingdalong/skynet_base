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
    return skynet.call(skynet.uniqueservice("clusterd"), "lua", "listen", "127.0.0.1", listen_port)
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

function Nodes.application(id, endpoint)
    local name = "app-" .. id
    cluster.reload({ [name] = endpoint })
    skynet.call(skynet.uniqueservice("clusterd"), "lua", "sender", name)
    return cluster.proxy(name, "@application")
end

return Nodes
