local error_code = require("error_code")
local frame = require("network.frame")
local rpc = require("rpc")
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
        local endpoint = node:launch("app_endpoint", 1, { app = app.id, workers = workers }, ".app_endpoint")[1]
        local _, port = require("network.nodes").open(0)
        require("log").info("app", "listen", "app=%s endpoint=127.0.0.1:%d", app.id, port)
        assert(rpc.call(endpoint, "announce", port) == error_code.succ)
    end)
end

return AppHost
