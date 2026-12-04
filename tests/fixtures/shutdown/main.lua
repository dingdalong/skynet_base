local node = require("node")

node.init(function(instance)
    instance:launch("shutdown_worker", 1, {}, ".shutdown_worker_1")
    instance:launch("shutdown_worker", 1, { secondary = true }, ".shutdown_worker_2")
end)
