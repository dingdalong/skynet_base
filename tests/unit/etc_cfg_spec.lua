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
        runtime = { control_dir = "/tmp" },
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
                [".gateway"] = { commands = { update = true, publish_batch = true } },
            },
        },
    }
end

---@return table
local function override_config()
    return {
        runtime = { debug_console_port = 18001 },
    }
end

---@param mutate fun(common: table, override: table, env: table)
---@param expected string
---@param schema table|function?
local function assert_build_error(mutate, expected, schema)
    local common = common_config()
    local override = override_config()
    local env = {}
    mutate(common, override, env)
    local ok, err = pcall(loader.build, common, override, schema, env)
    assert.is_false(ok)
    assert.matches(expected, tostring(err))
end

describe("config.loader", function()
    it("按默认值 → 可选覆盖 → 环境变量顺序合并并补齐 database.service", function()
        local config = loader.build(
            common_config(),
            { runtime = { control_dir = "/tmp/override/", debug_console_port = 18001 } },
            nil,
            { runtime = { debug_console_port = 18009 } }
        )

        assert.are.equal(8, config.worker_thread)
        assert.are.equal("/tmp/override", config.runtime.control_dir)
        assert.are.equal(18009, config.runtime.debug_console_port)
        assert.are.equal("database.base", config.database.service)
        assert.are.equal(18082, config.cluster.port)
        assert.are.equal("127.0.0.1:18081", config.cluster.peers.center)
    end)

    it("覆盖配置与环境变量不能覆盖 Skynet 工作线程数", function()
        local common = common_config()
        local config = loader.build(common, { worker_thread = 2 }, nil, { worker_thread = 3 })
        assert.are.equal(8, config.worker_thread)
    end)

    it("深度合并时不修改公共配置、覆盖配置和环境变量表", function()
        local common = common_config()
        local override = override_config()
        local env = { runtime = { control_dir = "/tmp/node-a" } }
        local original_common = deep_copy(common)
        local original_override = deep_copy(override)
        local original_env = deep_copy(env)

        loader.build(common, override, nil, env)

        assert.are.same(original_common, common)
        assert.are.same(original_override, override)
        assert.are.same(original_env, env)
    end)

    it("调用项目自定义 schema 的 normalize 和 validate", function()
        local common = common_config()
        common.application = {}
        local schema = {
            normalize = function(config)
                loader.normalize_application(config)
            end,
            validate = function(config, helpers)
                helpers.validate_application(config)
                helpers.integer_field(config.custom_limit, "custom_limit", 1, 100)
            end,
        }
        local built = loader.build(common, { application = { instances = 2 }, custom_limit = 50 }, schema)
        assert.are.equal(2, built.application.instances)
        assert.are.equal(50, built.custom_limit)

        assert_build_error(function(c, ov)
            c.application = {}
            ov.custom_limit = 0
        end, "custom_limit", schema)
    end)

    it("应用环境变量指定的实例数优先于覆盖文件，未指定时回退工作线程数", function()
        local common = common_config()
        common.application = {}
        local schema = {
            normalize = loader.normalize_application,
            validate = loader.validate_application,
        }
        local overridden = loader.build(common, { application = { instances = 2 } }, schema,
            { application = { instances = 3 } })
        assert.are.equal(3, overridden.application.instances)
        local defaulted = loader.build(common, {}, schema)
        assert.are.equal(8, defaulted.application.instances)
    end)

    it("支持通过 SKYNET_CFG_OVERRIDE 加载覆盖文件并拒绝非法文件", function()
        local path = os.tmpname()
        local saved_getenv = os.getenv
        local saved_common = package.loaded["etc.cfg.common"]
        finally(function()
            os.getenv = saved_getenv
            package.loaded["etc.cfg.common"] = saved_common
            os.remove(path)
        end)
        local handle <close> = assert(io.open(path, "wb"))
        assert(handle:write("return { runtime = { control_dir = '/tmp/from-override', debug_console_port = 18010 } }\n"))
        assert(handle:flush())
        package.loaded["etc.cfg.common"] = common_config()
        os.getenv = function(name)
            if name == "SKYNET_CFG_OVERRIDE" then return path end
            if name == "SKYNET_DEBUG_CONSOLE_PORT" then return "18011" end
            return nil
        end
        local built = loader.load()
        assert.are.equal("/tmp/from-override", built.runtime.control_dir)
        assert.are.equal(18011, built.runtime.debug_console_port)

        os.getenv = function(name)
            if name == "SKYNET_CFG_OVERRIDE" then return path .. ".missing" end
            return nil
        end
        local ok, err = pcall(loader.load)
        assert.is_false(ok)
        assert.matches("无法加载服务器覆盖配置", tostring(err))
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
        assert.are.equal("/tmp", project.runtime.control_dir)
        assert.is_nil(project.runtime.debug_console_port)
        assert.are.equal("../server_template/", project.runtime.template_root)
        assert.are.equal("../server_template/3rd/skynet/", project.runtime.skynet_root)
        assert.are.equal("../../common/proto", project.protocol.agent_gateway_schema_dir)

        local template = from_layout()
        assert.are.equal("./", template.runtime.template_root)
        assert.are.equal("./3rd/skynet/", template.runtime.skynet_root)
    end)

    it("拒绝无效的工作线程数、控制目录、调试端口和数据库配置", function()
        assert_build_error(function(common) common.worker_thread = 0 end, "worker_thread")
        assert_build_error(function(_, ov) ov.runtime.control_dir = "relative" end, "runtime.control_dir")
        assert_build_error(function(_, ov) ov.runtime.control_dir = "/" end, "runtime.control_dir")
        assert_build_error(function(_, ov) ov.runtime.debug_console_port = 0 end, "runtime.debug_console_port")
        assert_build_error(function(common) common.database.port = 65536 end, "database.port")
        assert_build_error(function(common) common.database.service = "" end, "database.service")
        assert_build_error(function(common)
            common.database.password = false
        end, "database.password")
        assert_build_error(function(common)
            common.database.password = "secret"
            common.database.name = ""
        end, "database.name")
    end)

    it("提供共享 app_cluster() 并校验 cluster 的 bind_host、端口、peers、key_file 与 exposed 白名单", function()
        local app_common = common_config()
        app_common.cluster = loader.app_cluster()
        app_common.cluster.peers.v6 = "[::1]:18081"
        local built = loader.build(app_common, {})
        assert.are.equal("127.0.0.1", built.cluster.bind_host)
        assert.are.equal(0, built.cluster.port)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.hello)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.finish)
        assert.is_nil(built.cluster.exposed[".app_endpoint"].commands.disconnect)
        assert.is_nil(built.cluster.exposed[".app_endpoint"].commands.events)
        assert.is_nil(built.cluster.exposed[".app_endpoint"].require_app_key)

        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "CLUSTER_BIND_HOST" then return "0.0.0.0" end
            if name == "APP_CLUSTER_PORT" then return "18090" end
            if name == "APP_CENTER_ADDR" then return "app-center.demo-core.svc:18081" end
            if name == "APP_CENTER_PORT" then return "19999" end
            return nil
        end
        local env_cfg = loader.app_cluster_env()
        assert.same({
            bind_host = "0.0.0.0",
            port = 18090,
            peers = { center = "app-center.demo-core.svc:18081" },
        }, env_cfg)

        assert_build_error(function(common) common.cluster.bind_host = "" end, "cluster.bind_host")
        assert_build_error(function(common) common.cluster.bind_host = "0.0.0.0 bad" end, "cluster.bind_host")
        assert_build_error(function(common) common.cluster.port = 70000 end, "cluster.port")
        assert_build_error(function(common) common.cluster.peers.center = "" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:abc" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:0" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:70000" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.key_file = "" end, "cluster.key_file")
        assert_build_error(function(common)
            common.cluster.exposed[".gateway"].commands.update = "yes"
        end, "cluster.exposed.%.gateway.commands.update")
    end)

    it("mongo_database_env 仅读取 MONGO_ROOT_PASSWORD_FILE 并去掉末尾换行", function()
        local path = os.tmpname()
        local empty_path = os.tmpname()
        local saved_getenv = os.getenv
        finally(function()
            os.getenv = saved_getenv
            os.remove(path)
            os.remove(empty_path)
        end)

        local handle <close> = assert(io.open(path, "wb"))
        assert(handle:write("secret-from-file\n\n"))
        assert(handle:flush())

        os.getenv = function(name)
            if name == "MONGO_HOST" then return "127.0.0.1" end
            if name == "MONGO_PORT" then return "27017" end
            if name == "MONGO_ROOT_PASSWORD" then return "legacy-ignored" end
            if name == "MONGO_ROOT_PASSWORD_FILE" then return path end
            return nil
        end
        assert.same({
            host = "127.0.0.1",
            port = 27017,
            password = "secret-from-file",
        }, loader.mongo_database_env())

        os.getenv = function(name)
            if name == "MONGO_ROOT_PASSWORD" then return "legacy-only" end
            return nil
        end
        assert.is_nil(loader.mongo_database_env())

        os.getenv = function(name)
            if name == "MONGO_ROOT_PASSWORD_FILE" then return empty_path end
            return nil
        end
        assert.error_matches(function()
            loader.mongo_database_env()
        end, "密码文件为空")

        os.getenv = function(name)
            if name == "MONGO_ROOT_PASSWORD_FILE" then return path .. ".missing" end
            return nil
        end
        assert.error_matches(function()
            loader.mongo_database_env()
        end, "无法读取服务器配置 MONGO_ROOT_PASSWORD_FILE")
    end)
end)
