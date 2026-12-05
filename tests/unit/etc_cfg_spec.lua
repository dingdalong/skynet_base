local loader = require("config.loader")

---@param value any
---@return any
local function deep_copy(value)
    if type(value) ~= "table" then
        return value
    end
    local copied = {}
    for key, item in pairs(value) do
        copied[key] = deep_copy(item)
    end
    return copied
end

---@return table
local function common_config()
    return {
        worker_thread = 8,
        database = { host = "localhost", port = 27017 },
        runtime = { control_port = 18000 },
        protocol = {
            agent_gateway_schema_dir = "../../common/proto",
        },
        cluster = {
            port = 18082,
            peers = {
                center = "127.0.0.1:18081",
                gateway = "127.0.0.1:18082",
            },
            key_file = "./gateway.key",
            exposed = {
                [".app_routes"] = { commands = { update = true, publish = true } },
            },
        },
    }
end

---@return table
local function channel_config()
    return {
        runtime = { control_port = 18001 },
    }
end

---@param mutate fun(common: table, channel: table)
---@param expected string
---@param schema table|function?
local function assert_build_error(mutate, expected, schema)
    local common = common_config()
    local channel = channel_config()
    mutate(common, channel)
    local ok, err = pcall(loader.build, common, channel, "test", schema)
    assert.is_false(ok)
    assert.matches(expected, tostring(err))
end

describe("config.loader", function()
    it("合并渠道配置并默认补齐 database.service 为 database.base", function()
        local config = loader.build(common_config(), channel_config(), "test")

        assert.are.equal("test", config.channel)
        assert.are.equal(8, config.worker_thread)
        assert.are.equal(18001, config.runtime.control_port)
        assert.are.equal("database.base", config.database.service)
        assert.are.equal(18082, config.cluster.port)
        assert.are.equal("127.0.0.1:18081", config.cluster.peers.center)
    end)

    it("渠道配置不能覆盖 Skynet 工作线程数", function()
        local common = common_config()
        local channel = channel_config()
        channel.worker_thread = 2

        local config = loader.build(common, channel, "test")

        assert.are.equal(8, config.worker_thread)
    end)

    it("深度合并时不修改公共配置和渠道配置", function()
        local common = common_config()
        local channel = channel_config()
        local original_common = deep_copy(common)
        local original_channel = deep_copy(channel)

        loader.build(common, channel, "test")

        assert.are.same(original_common, common)
        assert.are.same(original_channel, channel)
    end)

    it("调用项目自定义 schema 的 normalize 和 validate", function()
        local common = common_config()
        common.application = {}
        local schema = {
            normalize = function(config, base)
                loader.normalize_application(config, base)
            end,
            validate = function(config, helpers)
                helpers.validate_application(config)
                helpers.integer_field(config.custom_limit, "custom_limit", 1, 100)
            end,
        }
        local channel = { application = { instances = 2 }, custom_limit = 50 }
        local built = loader.build(common, channel, "test", schema)
        assert.are.equal(2, built.application.instances)
        assert.are.equal(50, built.custom_limit)

        assert_build_error(function(c, ch)
            c.application = {}
            ch.custom_limit = 0
        end, "custom_limit", schema)
    end)

    it("应用容器指定的实例数优先于渠道默认值", function()
        local common = common_config()
        common.application = { instances = 3 }
        local schema = {
            normalize = loader.normalize_application,
            validate = loader.validate_application,
        }
        local config = loader.build(common, { application = { instances = 2 } }, "test", schema)
        assert.are.equal(3, config.application.instances)
    end)

    it("从同一份启动配置导出节点与模板测试的目录", function()
        local saved = package.loaded.skynet
        finally(function() package.loaded.skynet = saved end)

        local function from_layout(template_root)
            local values = { template_root = template_root }
            assert(loadfile("etc/config.path", "t", values))()
            package.loaded.skynet = { getenv = function(key) return values[key] end }
            return loader.defaults()
        end

        local project = from_layout("../server_template/")
        assert.are.equal("../server_template/", project.runtime.template_root)
        assert.are.equal("../server_template/3rd/skynet/", project.runtime.skynet_root)
        assert.are.equal("../../common/proto", project.protocol.agent_gateway_schema_dir)

        local template = from_layout()
        assert.are.equal("./", template.runtime.template_root)
        assert.are.equal("./3rd/skynet/", template.runtime.skynet_root)
    end)

    it("拒绝无效的工作线程数、控制端口和数据库配置", function()
        assert_build_error(function(common) common.worker_thread = 0 end, "worker_thread")
        assert_build_error(function(_, channel) channel.runtime.control_port = 0 end, "runtime.control_port")
        assert_build_error(function(common) common.database.port = 65536 end, "database.port")
        assert_build_error(function(common) common.database.service = "" end, "database.service")
        assert_build_error(function(common)
            common.database.password = "secret"
            common.database.name = ""
        end, "database.name")
    end)

    it("校验 cluster 的端口、peers、key_file 与 exposed 白名单", function()
        local app_common = common_config()
        app_common.cluster = {
            port = 0,
            peers = { center = "127.0.0.1:18081" },
            exposed = {
                [".app_endpoint"] = {
                    commands = { hello = true, drain = true },
                    require_app_key = true,
                },
            },
        }
        local built = loader.build(app_common, {}, "test")
        assert.are.equal(0, built.cluster.port)
        assert.is_true(built.cluster.exposed[".app_endpoint"].require_app_key)

        assert_build_error(function(common) common.cluster.port = 70000 end, "cluster.port")
        assert_build_error(function(common) common.cluster.peers.center = "" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.key_file = "" end, "cluster.key_file")
        assert_build_error(function(common)
            common.cluster.exposed[".app_routes"].commands.update = "yes"
        end, "cluster.exposed.%.app_routes.commands.update")
        assert_build_error(function(common)
            common.cluster.exposed[".app_routes"].require_app_key = "yes"
        end, "cluster.exposed.%.app_routes.require_app_key")
    end)
end)
