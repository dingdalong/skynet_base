local Loader = {}

---@class server.RuntimeConfig
---@field control_dir string 控制文件目录
---@field debug_console_port integer? 调试控制台端口（可选）
---@field template_root string 模板根目录
---@field skynet_root string Skynet 根目录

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

---@class server.ClusterConfig
---@field bind_host string?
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
---@field worker_thread integer
---@field protocol { agent_gateway_schema_dir: string }
---@field database server.DatabaseConfig?
---@field cluster server.ClusterConfig?

---@param name string
---@return string?
function Loader.env(name)
    local value = os.getenv(name)
    if value == nil or value == "" then
        return nil
    end
    return value
end

---@param name string
---@return number|string|nil
function Loader.env_number(name)
    local raw = Loader.env(name)
    if raw == nil then
        return nil
    end
    return tonumber(raw) or raw
end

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
function Loader.endpoint_field(value, field)
    local endpoint = Loader.string_field(value, field)
    local host, raw_port = endpoint:match("^(%[[%x:]+%]):(%d+)$")
    if not host then
        host, raw_port = endpoint:match("^([^:%s]+):(%d+)$")
    end
    local port = raw_port and math.tointeger(raw_port) or nil
    if not host or not port or port < 1 or port > 65535 then
        error(string.format("服务器配置 %s 必须是合法的 host:port 地址", field))
    end
    return endpoint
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
    return {
        worker_thread = tonumber(skynet.getenv("thread")),
        runtime = {
            control_dir = "/tmp",
            template_root = skynet.getenv("template_root"),
            skynet_root = skynet.getenv("skynet_root"),
        },
        protocol = {
            agent_gateway_schema_dir = skynet.getenv("common_root") .. "proto",
        },
    }
end

---读取模板级环境变量覆盖。
---@return table
function Loader.template_env()
    local env = {}
    local control_dir = Loader.env("NODE_CONTROL_DIR")
    local debug_port = Loader.env_number("SKYNET_DEBUG_CONSOLE_PORT")
    if control_dir or debug_port ~= nil then
        env.runtime = {
            control_dir = control_dir,
            debug_console_port = debug_port,
        }
    end
    return env
end

---构造平台数据库默认配置。
---@param service_name string?
---@return server.DatabaseConfig
function Loader.mongo_database(service_name)
    return {
        host = "127.0.0.1",
        port = 18083,
        name = "skynet_agent",
        authdb = "admin",
        username = "root",
        service = service_name or "database.base",
    }
end

---@param path string
---@param field string
---@return string
local function read_secret_file(path, field)
    local file, err = io.open(path, "rb")
    assert(file, string.format("无法读取服务器配置 %s 指向的文件 %s: %s", field, path, tostring(err)))
    local content = file:read("a")
    file:close()
    assert(type(content) == "string", string.format("无法读取服务器配置 %s 指向的文件 %s", field, path))
    local trimmed = content:gsub("\n+$", "")
    assert(trimmed ~= "", string.format("服务器配置 %s 指向的密码文件为空", field))
    return trimmed
end

---读取平台数据库环境变量覆盖。
---@return table?
function Loader.mongo_database_env()
    local host = Loader.env("MONGO_HOST")
    local port = Loader.env_number("MONGO_PORT")
    local password_file = Loader.env("MONGO_ROOT_PASSWORD_FILE")
    local password = password_file and read_secret_file(password_file, "MONGO_ROOT_PASSWORD_FILE") or nil
    if not host and port == nil and not password then
        return nil
    end
    return {
        host = host,
        port = port,
        password = password,
    }
end

---从 APP_DATABASE_CONFIG 环境变量构造应用节点专属数据库连接配置。
---@param service_name string?
---@param required boolean?
---@return server.DatabaseConfig?
function Loader.app_database(service_name, required)
    local settings = Loader.env("APP_DATABASE_CONFIG")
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

---构造应用节点默认配置段。
---@return table
function Loader.application_defaults()
    return {}
end

---读取应用节点环境变量覆盖。
---@return table?
function Loader.application_env()
    local id = Loader.env("APP_ID")
    local schema = Loader.env("APP_SCHEMA")
    local instances = Loader.env_number("APP_INSTANCES")
    local key = Loader.env("APP_REGISTRATION_KEY")
    if not id and not schema and instances == nil and not key then
        return nil
    end
    return {
        id = id,
        schema = schema,
        instances = instances,
        key = key,
    }
end

---读取集群对端地址环境变量，优先完整 host:port，回退本地端口。
---@param addr_env string
---@param port_env string?
---@return string?
function Loader.cluster_peer(addr_env, port_env)
    local addr = Loader.env(addr_env)
    if addr then
        return addr
    end
    local port = port_env and Loader.env(port_env) or nil
    if port then
        return "127.0.0.1:" .. port
    end
    return nil
end

---构造应用节点共享集群默认配置。
---@return server.ClusterConfig
function Loader.app_cluster()
    return {
        bind_host = "127.0.0.1",
        port = 0,
        peers = {
            center = "127.0.0.1:18081",
        },
        exposed = {
            [".app_endpoint"] = {
                commands = {
                    hello = true,
                    request = true,
                    drain = true,
                    finish = true,
                },
            },
        },
    }
end

---读取应用节点共享集群环境变量覆盖。
---@return table?
function Loader.app_cluster_env()
    local bind_host = Loader.env("CLUSTER_BIND_HOST")
    local port = Loader.env_number("APP_CLUSTER_PORT")
    local center = Loader.cluster_peer("APP_CENTER_ADDR", "APP_CENTER_PORT")
    if not bind_host and port == nil and not center then
        return nil
    end
    return {
        bind_host = bind_host,
        port = port,
        peers = center and {
            center = center,
        } or nil,
    }
end

---规范化并校验应用节点公共配置段。
---@param config table
function Loader.normalize_application(config)
    local app = Loader.table_field(config.application or {}, "application")
    config.application = app
    app.instances = app.instances or config.worker_thread
end

---@param config table
function Loader.validate_application(config)
    local app = Loader.table_field(config.application, "application")
    Loader.integer_field(app.instances, "application.instances", 1, 32)
end

---@param cluster table
local function validate_cluster(cluster)
    if cluster.bind_host ~= nil then
        local bind_host = Loader.string_field(cluster.bind_host, "cluster.bind_host")
        assert(not bind_host:find("%s"), "服务器配置 cluster.bind_host 不能包含空白字符")
    end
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
            Loader.endpoint_field(endpoint, "cluster.peers." .. peer_name)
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
        end
    end
end

---@param config server.TemplateConfig
local function validate_template(config)
    Loader.integer_field(config.worker_thread, "worker_thread", 1, 32)
    if config.database ~= nil then
        local database = Loader.table_field(config.database, "database")
        Loader.string_field(database.host, "database.host")
        Loader.integer_field(database.port, "database.port", 1, 65535)
        if database.service == nil then
            database.service = "database.base"
        else
            Loader.string_field(database.service, "database.service")
        end
        if database.password ~= nil then
            Loader.string_field(database.password, "database.password")
            for _, key in ipairs({ "name", "authdb", "username" }) do
                Loader.string_field(database[key], "database." .. key)
            end
        end
    end
    local runtime = Loader.table_field(config.runtime, "runtime")
    runtime.control_dir = Loader.safe_absolute_path(runtime.control_dir, "runtime.control_dir"):gsub("/+$", "")
    assert(runtime.control_dir ~= "", "服务器配置 runtime.control_dir 不能是根目录")
    if runtime.debug_console_port ~= nil then
        Loader.integer_field(runtime.debug_console_port, "runtime.debug_console_port", 1, 65535)
    end
    local protocol = Loader.table_field(config.protocol, "protocol")
    Loader.string_field(protocol.agent_gateway_schema_dir, "protocol.agent_gateway_schema_dir")
    if config.cluster ~= nil then
        validate_cluster(Loader.table_field(config.cluster, "cluster"))
    end
end

---@param path string?
---@return table
local function load_override(path)
    if not path then
        return {}
    end
    local chunk, load_err = loadfile(path, "t")
    if not chunk then
        error(string.format("无法加载服务器覆盖配置 %s: %s", path, tostring(load_err)))
    end
    local ok, override = pcall(chunk)
    if not ok then
        error(string.format("无法执行服务器覆盖配置 %s: %s", path, tostring(override)))
    end
    assert(type(override) == "table", "服务器覆盖配置必须返回 table")
    return override
end

---@param common table
---@param override table?
---@param schema table|function?
---@param env table?
---@return table
function Loader.build(common, override, schema, env)
    assert(type(common) == "table", "服务器公共配置必须是 table")
    if override ~= nil then
        assert(type(override) == "table", "服务器覆盖配置必须是 table")
    end
    if env ~= nil then
        assert(type(env) == "table", "服务器环境变量配置必须是 table")
    end

    local config = table.deep_copy(common)
    if override then
        merge(config, override)
    end
    if env then
        merge(config, env)
    end
    config.worker_thread = common.worker_thread

    if type(schema) == "table" and schema.normalize then
        schema.normalize(config)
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
    local common = require("etc.cfg.common")
    local override = load_override(Loader.env("SKYNET_CFG_OVERRIDE"))
    local env = Loader.template_env()
    if type(schema) == "table" and schema.env then
        merge(env, schema.env(Loader))
    end
    return Loader.build(common, override, schema, env)
end

return Loader
