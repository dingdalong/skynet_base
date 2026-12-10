local node = require("node")

node.init(function(instance)
    instance:launch("hello", 1)
end)
