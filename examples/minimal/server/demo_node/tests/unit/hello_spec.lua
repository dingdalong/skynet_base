local Scope = require("testkit.modules")
local domain_config = require("domain.config")
local schema = require("etc.cfg.schema")

describe("demo_node hello service", function()
    it("加载领域层 greeting 并返回带配置前缀的问候语", function()
        local scope = Scope.new({
            ["etc.cfg"] = {
                greeting = { prefix = "Hi" },
            },
            hello = false,
        })
        finally(function() scope:restore() end)

        local Hello = require("hello")
        local service = Hello:new()
        service:init()
        assert.are.equal("Hi, skynet!", service:greet({ source = 0, session = 0 }, "skynet"))
        assert.are.equal("Hi, world!", service:greet({ source = 0, session = 0 }, ""))
    end)

    it("经 domain.config.build 校验必填 cluster.auth 与自定义 greeting.prefix", function()
        local common = {
            worker_thread = 2,
            runtime = { control_dir = "/tmp" },
            cluster = { auth = "none", bind_host = "127.0.0.1", port = 0 },
            greeting = { prefix = "Hello" },
        }
        local built = domain_config.build(common, nil, schema, { greeting = { prefix = "Hey" } })
        assert.are.equal("Hey", built.greeting.prefix)
        assert.are.equal("none", built.cluster.auth)

        assert.error_matches(function()
            domain_config.build(common, { greeting = { prefix = "" } }, schema)
        end, "greeting.prefix")
    end)
end)
