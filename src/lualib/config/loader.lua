local Loader = {}

---@class server.RuntimeConfig
---@field control_port integer
---@field root string 项目根目录
---@field template_root string 模板根目录
---@field skynet_root string Skynet 根目录
---@field file_control boolean?
---@field executable_search_path string?

---@class server.DatabaseConfig
---@field host string
---@field port integer
---@field name string?
---@field authdb string?
---@field username string?
---@field password string?
---@field service string?

---@class server.ClusterExposedRule
---@field commands table<string, boolean>
---@field require_app_key boolean?

---@class server.ClusterConfig
---@field port integer?
---@field peers table<string, string>?
---@field key_file string?
---@field exposed table<string, server.ClusterExposedRule>?

---@class server.ApplicationConfig
---@field id string?
---@field schema string?
---@field instances integer
---@field key string?

---@class server.TemplateConfig
---@field runtime server.RuntimeConfig
---@field channel string
---@field worker_thread integer
---@field protocol { agent_gateway_schema_dir: string }
---@field database server.DatabaseConfig?
---@field cluster server.ClusterConfig?

---@param target table
---@param source table
local function merge(target, source)
    for key, value in pairs(source) do
        if type(value) == "table" and type(target[key]) == "table" then
            merge(target[key], value)
        else
            target[key] = table.deep_copy(value)
        end
    end
end

---@param value any
---@param field string
---@param minimum integer
---@param maximum integer?
---@return integer
function Loader.integer_field(value, field, minimum, maximum)
    if
        type(value) ~= "number"
        or value % 1 ~= 0
        or value < minimum
        or (maximum and value > maximum)
    then
        local range = maximum
            and string.format("%d 到 %d", minimum, maximum)
            or string.format("大于等于 %d", minimum)
        error(string.format("服务器配置 %s 必须是 %s 的整数", field, range))
    end
    return value
end

---@param value any
---@param field string
---@return string
function Loader.string_field(value, field)
    if type(value) ~= "string" or value == "" then
        error(string.format("服务器配置 %s 必须是非空字符串", field))
    end
    return value
end

---@param value any
---@param field string
---@return table
function Loader.table_field(value, field)
    if type(value) ~= "table" then
        error(string.format("服务器配置 %s 必须是 table", field))
    end
    return value
end

---@param value any
---@param field string
---@return boolean
function Loader.boolean_field(value, field)
    if type(value) ~= "boolean" then
        error(string.format("服务器配置 %s 必须是 boolean", field))
    end
    return value
end

---@param value any
---@param field string
---@return string
function Loader.safe_absolute_path(value, field)
    local path = Loader.string_field(value, field)
    assert(
        path:match("^/[%w_./-]+$") and not path:find("..", 1, true),
        string.format("服务器配置 %s 必须是安全的绝对路径", field)
    )
    return path
end

---读取模板级默认运行参数。
---@return table
function Loader.defaults()
    local skynet = require("skynet")
    local common_root = skynet.getenv("common_root") or "../../common/"
    local root = skynet.getenv("root") or "./"
    local template_root = skynet.getenv("template_root") or root
    return {
        worker_thread = tonumber(skynet.getenv("thread")),
        runtime = {
            control_port = 18000,
            root = root,
            template_root = template_root,
            skynet_root = skynet.getenv("skynet_root") or template_root .. "3rd/skynet/",
            file_control = os.getenv("NODE_CONTROL_FILES") == "1",
            executable_search_path = (os.getenv("PATH") or "")
                .. ":/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
        },
        protocol = {
            agent_gateway_schema_dir = common_root .. "proto",
        },
    }
end

---从 MONGO_* 环境变量构造平台数据库连接配置。
---@param service_name string?
---@return server.DatabaseConfig
function Loader.mongo_database(service_name)
    return {
        host = os.getenv("MONGO_HOST") or "127.0.0.1",
        port = tonumber(os.getenv("MONGO_PORT") or "18083"),
        name = "skynet_agent",
        authdb = "admin",
        username = "root",
        password = os.getenv("MONGO_ROOT_PASSWORD"),
        service = service_name or "database.base",
    }
end

---从 APP_DATABASE_CONFIG 环境变量构造应用节点专属数据库连接配置。
---@param service_name string?
---@param required boolean?
---@return server.DatabaseConfig?
function Loader.app_database(service_name, required)
    local settings = os.getenv("APP_DATABASE_CONFIG")
    assert(settings or not required, "业务节点缺少应用数据库连接配置")
    if not settings then
        return nil
    end
    local ok, assigned = pcall(require("cjson").decode, settings)
    assert(ok and type(assigned) == "table", "应用数据库连接配置无效")
    assigned.port = math.tointeger(assigned.port)
    assigned.service = service_name or "database.base"
    return assigned
end

---读取应用节点公共环境变量。
---@return table
function Loader.application_defaults()
    return {
        id = os.getenv("APP_ID"),
        schema = os.getenv("APP_SCHEMA"),
        instances = tonumber(os.getenv("APP_INSTANCES") or ""),
        key = os.getenv("APP_REGISTRATION_KEY"),
    }
end

---规范化并校验应用节点公共配置段。
---@param config table
---@param common table
function Loader.normalize_application(config, common)
    local app = Loader.table_field(config.application or {}, "application")
    config.application = app
    local common_app = type(common.application) == "table" and common.application or {}
    app.instances = common_app.instances or app.instances or config.worker_thread
end

---@param config table
function Loader.validate_application(config)
    local app = Loader.table_field(config.application, "application")
    Loader.integer_field(app.instances, "application.instances", 1, 32)
end

---@param cluster table
local function validate_cluster(cluster)
    if cluster.port ~= nil then
        Loader.integer_field(cluster.port, "cluster.port", 0, 65535)
    end
    if cluster.key_file ~= nil then
        Loader.string_field(cluster.key_file, "cluster.key_file")
    end
    if cluster.peers ~= nil then
        local peers = Loader.table_field(cluster.peers, "cluster.peers")
        for peer_name, endpoint in pairs(peers) do
            Loader.string_field(peer_name, "cluster.peers key")
            Loader.string_field(endpoint, "cluster.peers." .. peer_name)
        end
    end
    if cluster.exposed ~= nil then
        local exposed = Loader.table_field(cluster.exposed, "cluster.exposed")
        for service_name, rule in pairs(exposed) do
            Loader.string_field(service_name, "cluster.exposed key")
            local entry = Loader.table_field(rule, "cluster.exposed." .. service_name)
            local commands = Loader.table_field(entry.commands, "cluster.exposed." .. service_name .. ".commands")
            for command, allowed in pairs(commands) do
                Loader.string_field(command, "cluster.exposed." .. service_name .. ".commands key")
                Loader.boolean_field(allowed, "cluster.exposed." .. service_name .. ".commands." .. command)
            end
            if entry.require_app_key ~= nil then
                Loader.boolean_field(entry.require_app_key, "cluster.exposed." .. service_name .. ".require_app_key")
            end
        end
    end
end

---@param config server.TemplateConfig
local function validate_template(config)
    Loader.integer_field(config.worker_thread, "worker_thread", 1, 32)
    Loader.string_field(config.channel, "channel")
    if config.database ~= nil then
        local database = Loader.table_field(config.database, "database")
        Loader.string_field(database.host, "database.host")
        Loader.integer_field(database.port, "database.port", 1, 65535)
        if database.service == nil then
            database.service = "database.base"
        else
            Loader.string_field(database.service, "database.service")
        end
        if database.password then
            for _, key in ipairs({ "name", "authdb", "username", "password" }) do
                Loader.string_field(database[key], "database." .. key)
            end
        end
    end
    local runtime = Loader.table_field(config.runtime, "runtime")
    Loader.integer_field(runtime.control_port, "runtime.control_port", 1, 65535)
    for _, key in ipairs({ "root", "template_root", "skynet_root" }) do
        Loader.string_field(runtime[key], "runtime." .. key)
    end
    if runtime.file_control ~= nil then
        Loader.boolean_field(runtime.file_control, "runtime.file_control")
    end
    local protocol = Loader.table_field(config.protocol, "protocol")
    Loader.string_field(protocol.agent_gateway_schema_dir, "protocol.agent_gateway_schema_dir")
    if config.cluster ~= nil then
        validate_cluster(Loader.table_field(config.cluster, "cluster"))
    end
end

---@param common table
---@param channel_config table
---@param channel_name string
---@param schema table|function?
---@return table
function Loader.build(common, channel_config, channel_name, schema)
    assert(type(common) == "table", "服务器公共配置必须是 table")
    assert(type(channel_config) == "table", "服务器渠道配置必须是 table")

    local config = table.deep_copy(common)
    merge(config, channel_config)
    config.channel = channel_name
    config.worker_thread = common.worker_thread

    if type(schema) == "table" and schema.normalize then
        schema.normalize(config, common, channel_config)
    end

    validate_template(config)

    if type(schema) == "function" then
        schema(config, Loader)
    elseif type(schema) == "table" and schema.validate then
        schema.validate(config, Loader)
    end
    return config
end

---@param schema table|function?
---@return table
function Loader.load(schema)
    local channel_name = os.getenv("SKYNET_CFG_CHANNEL")
    if not channel_name or channel_name == "" then
        channel_name = "develop"
    end
    if not channel_name:match("^[%a][%w_]*$") then
        error("SKYNET_CFG_CHANNEL 只能包含字母、数字和下划线，且必须以字母开头")
    end

    local common = require("etc.cfg.common")
    local loaded, channel_config = pcall(require, "etc.cfg.channel." .. channel_name)
    if not loaded then
        error(
            string.format(
                "无法加载服务器渠道配置 %s: %s",
                channel_name,
                tostring(channel_config)
            )
        )
    end

    return Loader.build(common, channel_config, channel_name, schema)
end

return Loader
