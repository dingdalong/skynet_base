local frame = require("network.frame")
local protobuf = require("helper.protobuf")

local AppHost = {}

---@param after_workers fun(node: base.Node, workers: integer[])?
function AppHost.start(after_workers)
    require("node").init(function(node)
        local config = require("etc.cfg")
        local app = config.application
        assert(frame.valid_app(app.id) and app.schema, "缺少应用节点配置")
        node:launch((config.database and config.database.service) or "database.base", 1, nil, ".database")
        protobuf.load(config.protocol.agent_gateway_schema_dir, app.schema)
        local workers = node:launch(app.id:gsub("-", "_"), app.instances)
        if after_workers then
            after_workers(node, workers)
        end
        local listen_port = (config.cluster and config.cluster.port) or 0
        local bind_host = (config.cluster and config.cluster.bind_host) or "127.0.0.1"
        local _, port = require("network.nodes").open(listen_port)
        require("log").info("app", "listen", "app=%s endpoint=%s:%d", app.id, bind_host, port)
        node:launch("app_endpoint", 1, { app = app.id, workers = workers, port = port }, ".app_endpoint")
    end)
end

return AppHost
