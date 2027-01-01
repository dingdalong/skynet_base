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
        cluster = {
            auth = "allowlist",
            port = 18082,
            peers = {
                center = "127.0.0.1:18081",
                entry = "127.0.0.1:18082",
            },
            exposed = {
                [".entry"] = { commands = { update = true, publish_batch = true } },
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
        local schema = {
            normalize = function(config)
                config.custom_limit = config.custom_limit or config.worker_thread
            end,
            validate = function(config, helpers)
                helpers.integer_field(config.custom_limit, "custom_limit", 1, 100)
            end,
        }
        local built = loader.build(common, { custom_limit = 50 }, schema)
        assert.are.equal(50, built.custom_limit)
        local defaulted = loader.build(common, {}, schema)
        assert.are.equal(8, defaulted.custom_limit)

        assert_build_error(function(_, ov)
            ov.custom_limit = 0
        end, "custom_limit", schema)
    end)

    it("integer_field 严格校验 Lua 整数子类型，拒绝浮点整数、科学计数法、非有限数与浮点环境变量", function()
        assert.are.equal(28800, loader.integer_field(28800, "calendar.tz_offset_sec", -43200, 50400))
        assert.are.equal(-43200, loader.integer_field(-43200, "calendar.tz_offset_sec", -43200, 50400))

        for _, bad in ipairs({ 28800.0, 1.0, 1e4, 28800.5, math.huge, -math.huge, 0 / 0, "28800", false }) do
            assert.error_matches(function()
                loader.integer_field(bad, "calendar.tz_offset_sec", -43200, 50400)
            end, "calendar.tz_offset_sec")
        end

        assert_build_error(function(_, ov)
            ov.runtime.debug_console_port = 18001.0
        end, "runtime.debug_console_port")
        assert_build_error(function(common)
            common.database.port = 27017.0
        end, "database.port")

        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "SKYNET_DEBUG_CONSOLE_PORT" then return "18011.0" end
            return nil
        end
        local env = loader.base_env()
        assert.error_matches(function()
            loader.build(common_config(), {}, nil, env)
        end, "runtime.debug_console_port")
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

    it("从同一份启动配置导出节点、多层与底座测试的目录", function()
        local saved = package.loaded.skynet
        finally(function() package.loaded.skynet = saved end)

        local function from_layout(base_root, extra_layers)
            local values = { base_root = base_root, extra_layers = extra_layers }
            assert(loadfile("etc/config.path", "t", values))()
            package.loaded.skynet = { getenv = function(key) return values[key] end }
            return loader.defaults(), values
        end

        local project, pvalues = from_layout("../skynet_base/", "../custom_layer/")
        assert.are.equal("/tmp", project.runtime.control_dir)
        assert.is_nil(project.runtime.debug_console_port)
        assert.are.equal("../skynet_base/", project.runtime.base_root)
        assert.are.equal("../skynet_base/3rd/skynet/", project.runtime.skynet_root)
        assert.are.equal("./;../custom_layer/;../skynet_base/", project.runtime.layer_roots)
        assert.are.equal("./;../custom_layer/;../skynet_base/", pvalues.layer_roots)
        assert.matches("%.%./custom_layer/src/lualib/%?%.lua", pvalues.lua_path)
        assert.is_nil(pvalues.lua_path:find("../custom_layer/src/lualib/base/", 1, true))
        assert.is_truthy(pvalues.lua_path:find("../skynet_base/src/lualib/base/?.lua", 1, true))

        local base, bvalues = from_layout()
        assert.are.equal("./", base.runtime.base_root)
        assert.are.equal("./3rd/skynet/", base.runtime.skynet_root)
        assert.are.equal("./", base.runtime.layer_roots)
        assert.are.equal("./", bvalues.layer_roots)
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

    it("校验 cluster 的必填 auth、bind_host、端口、peers 与 exposed 白名单，且支持 mongo_database 参数化库名", function()
        local base_common = common_config()
        base_common.cluster.bind_host = "127.0.0.1"
        base_common.cluster.peers.v6 = "[::1]:18081"
        local built = loader.build(base_common, {})
        assert.are.equal("127.0.0.1", built.cluster.bind_host)

        local none_common = common_config()
        none_common.cluster = { auth = "none", port = 18090 }
        assert.are.equal("none", loader.build(none_common, {}).cluster.auth)

        local db = loader.mongo_database("game_db", "database.custom")
        assert.are.equal("game_db", db.name)
        assert.are.equal(27017, db.port)
        assert.are.equal("database.custom", db.service)
        local custom_port_db = loader.mongo_database("game_db", nil, 27018)
        assert.are.equal(27018, custom_port_db.port)
        assert.are.equal("database.base", custom_port_db.service)
        assert.error_matches(function() loader.mongo_database("") end, "database.name")
        assert.error_matches(function() loader.mongo_database("game_db", nil, 0) end, "database.port")

        assert_build_error(function(common) common.cluster.auth = nil end, "cluster.auth")
        assert_build_error(function(common) common.cluster.auth = "invalid" end, "cluster.auth")
        assert_build_error(function(common) common.cluster.auth = "none" end, "禁止配置 cluster.exposed")
        assert_build_error(function(common) common.cluster.bind_host = "" end, "cluster.bind_host")
        assert_build_error(function(common) common.cluster.bind_host = "0.0.0.0 bad" end, "cluster.bind_host")
        assert_build_error(function(common) common.cluster.port = 70000 end, "cluster.port")
        assert_build_error(function(common) common.cluster.peers.center = "" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:abc" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:0" end, "cluster.peers.center")
        assert_build_error(function(common) common.cluster.peers.center = "127.0.0.1:70000" end, "cluster.peers.center")
        assert_build_error(function(common)
            common.cluster.exposed[".entry"].commands.update = "yes"
        end, "cluster.exposed.%.entry.commands.update")
    end)

    it("mongo_database_env 读取地址、账号与 MONGO_ROOT_PASSWORD_FILE 并去掉末尾换行", function()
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
            if name == "MONGO_USERNAME" then return "game_app" end
            if name == "MONGO_ROOT_PASSWORD_FILE" then return path end
            return nil
        end
        assert.same({
            host = "127.0.0.1",
            port = 27017,
            username = "game_app",
            password = "secret-from-file",
        }, loader.mongo_database_env())

        -- 仅设置 MONGO_USERNAME 时也能返回覆盖
        os.getenv = function(name)
            if name == "MONGO_USERNAME" then return "app_user" end
            return nil
        end
        assert.same({
            username = "app_user",
        }, loader.mongo_database_env())

        -- 未设置环境变量时返回 nil
        os.getenv = function()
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

    it("校验 runtime.log_level 默认值、合法值与环境变量覆盖，拒绝非法级别", function()
        local built = loader.build(common_config(), {})
        assert.are.equal("info", built.runtime.log_level)

        for _, level in ipairs({ "debug", "info", "warn", "error" }) do
            local cfg = loader.build(common_config(), { runtime = { log_level = level } })
            assert.are.equal(level, cfg.runtime.log_level)
        end

        assert_build_error(function(_, ov) ov.runtime.log_level = "trace" end, "runtime.log_level")
        assert_build_error(function(_, ov) ov.runtime.log_level = "" end, "runtime.log_level")
        assert_build_error(function(_, ov) ov.runtime.log_level = 10 end, "runtime.log_level")

        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "SKYNET_LOG_LEVEL" then return "debug" end
            return nil
        end
        local env = loader.base_env()
        assert.are.equal("debug", env.runtime.log_level)
        local from_env = loader.build(common_config(), {}, nil, env)
        assert.are.equal("debug", from_env.runtime.log_level)
    end)

    it("secret_file 支持可选/必填模式、去除末尾 CRLF 并保留空文件提示文案", function()
        local crlf_path = os.tmpname()
        local empty_crlf_path = os.tmpname()
        local saved_getenv = os.getenv
        finally(function()
            os.getenv = saved_getenv
            os.remove(crlf_path)
            os.remove(empty_crlf_path)
        end)

        local h1 <close> = assert(io.open(crlf_path, "wb"))
        assert(h1:write("token-value-123\r\n\r\n"))
        assert(h1:flush())

        local h2 <close> = assert(io.open(empty_crlf_path, "wb"))
        assert(h2:write("\r\n\n"))
        assert(h2:flush())

        os.getenv = function() return nil end
        assert.is_nil(loader.secret_file("APP_HMAC_SECRET_FILE"))
        assert.error_matches(function()
            loader.secret_file("APP_HMAC_SECRET_FILE", { required = true })
        end, "缺少服务器配置环境变量 APP_HMAC_SECRET_FILE")
        assert.error_matches(function()
            loader.secret_file("APP_HMAC_SECRET_FILE", { required = true, field = "auth.hmac_secret" })
        end, "缺少服务器配置环境变量 auth.hmac_secret")

        os.getenv = function(name)
            if name == "APP_HMAC_SECRET_FILE" then return crlf_path end
            return nil
        end
        assert.are.equal("token-value-123", loader.secret_file("APP_HMAC_SECRET_FILE", { required = true }))

        os.getenv = function(name)
            if name == "APP_HMAC_SECRET_FILE" then return empty_crlf_path end
            return nil
        end
        assert.error_matches(function()
            loader.secret_file("APP_HMAC_SECRET_FILE")
        end, "密码文件为空")
    end)

    it("深合并对连续数组整表替换不残留旧尾项，并校验 Redis 集群 db=0 与 username 限制（B-04）", function()
        local base = common_config()
        base.redis = {
            cluster_nodes = { "10.0.0.1:6379", "10.0.0.2:6379", "10.0.0.3:6379" },
            db = 0,
            key_prefix = "game:",
        }
        base.tags = { "a", "b", "c" }

        -- 用 1 元素数组覆盖默认 3 元素数组：必须整表替换，绝不残留 [2]、[3]
        local overridden = loader.build(base, {
            redis = {
                cluster_nodes = { "10.0.1.9:6379" },
            },
            tags = {},
            cluster = {},
        })
        assert.same({ "10.0.1.9:6379" }, overridden.redis.cluster_nodes)
        assert.same({}, overridden.tags)
        -- 用空表覆盖字典配置仍保留原字典字段
        assert.are.equal("allowlist", overridden.cluster.auth)
        assert.are.equal("game:", overridden.redis.key_prefix)

        -- 集群模式禁止非 0 db 与 username，单机模式允许
        assert.error_matches(function()
            loader.build(base, { redis = { db = 1 } })
        end, "集群模式仅支持 redis.db = 0")
        assert.error_matches(function()
            loader.build(base, { redis = { username = "acl_user" } })
        end, "集群模式暂不支持 redis.username")

        local standalone = common_config()
        standalone.redis = { host = "127.0.0.1", port = 6379, db = 2, username = "acl_user" }
        local ok_standalone = loader.build(standalone, {})
        assert.are.equal(2, ok_standalone.redis.db)
        assert.are.equal("acl_user", ok_standalone.redis.username)
    end)
end)
