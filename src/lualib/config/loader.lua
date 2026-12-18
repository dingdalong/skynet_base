local Loader = {}

local LOG_LEVELS = {
    debug = true,
    info = true,
    warn = true,
    error = true,
}

---@class server.RuntimeConfig
---@field control_dir string 控制文件目录
---@field debug_console_port integer? 调试控制台端口（可选）
---@field log_level ("debug"|"info"|"warn"|"error")? 日志级别（可选，默认 info）
---@field base_root string 底座根目录
---@field skynet_root string Skynet 根目录
---@field layer_roots string? 规范化后的多层根目录列表（分号分隔）

---@class config.SecretFileOptions
---@field required boolean? 未设置环境变量时是否报错（默认 false）
---@field field string? 报错提示中使用的字段名（默认 env_name）

---@class server.DatabaseConfig
---@field host string
---@field port integer
---@field name string?
---@field authdb string?
---@field username string?
---@field password string?
---@field service string?

---@class server.RedisConfig
---@field host string?
---@field port integer?
---@field db integer?
---@field username string?
---@field password string?
---@field service string?
---@field cluster_nodes string[]? Redis Cluster 启动节点列表（`host:port`）
---@field keepalive_sec integer? 心跳保活秒数（0 表示关闭，默认 60）
---@field key_prefix string? 全局键前缀（默认 ""）

---@class server.ClusterExposedRule
---@field commands table<string, boolean>

---@class server.ClusterConfig
---@field auth "none"|"allowlist" 跨节点调用鉴权模式（必填）
---@field bind_host string?
---@field port integer?
---@field peers table<string, string>?
---@field exposed table<string, server.ClusterExposedRule>?

---@class server.BaseConfig
---@field runtime server.RuntimeConfig
---@field worker_thread integer
---@field database server.DatabaseConfig?
---@field redis server.RedisConfig?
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

---@param value table
---@return boolean
local function is_sequence_array(value)
    local count = #value
    if count == 0 then
        return false
    end
    local total = 0
    for key in pairs(value) do
        total = total + 1
        if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > count then
            return false
        end
    end
    return total == count
end

---@param target table
---@param source table
local function merge(target, source)
    for key, value in pairs(source) do
        local existing = target[key]
        if
            type(value) == "table"
            and type(existing) == "table"
            and not is_sequence_array(value)
            and not is_sequence_array(existing)
        then
            merge(existing, value)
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

---读取底座级默认运行参数。
---@return table
function Loader.defaults()
    local skynet = require("skynet")
    return {
        worker_thread = tonumber(skynet.getenv("thread")),
        runtime = {
            control_dir = "/tmp",
            log_level = "info",
            base_root = skynet.getenv("base_root"),
            skynet_root = skynet.getenv("skynet_root"),
            layer_roots = skynet.getenv("layer_roots"),
        },
    }
end

---读取底座级环境变量覆盖。
---@return table
function Loader.base_env()
    local env = {}
    local control_dir = Loader.env("NODE_CONTROL_DIR")
    local debug_port = Loader.env_number("SKYNET_DEBUG_CONSOLE_PORT")
    local log_level = Loader.env("SKYNET_LOG_LEVEL")
    if control_dir or debug_port ~= nil or log_level then
        env.runtime = {
            control_dir = control_dir,
            debug_console_port = debug_port,
            log_level = log_level,
        }
    end
    return env
end

---构造 MongoDB 默认连接配置（由调用方指定数据库名，默认标准端口 27017）。
---@param database_name string
---@param service_name string?
---@param port integer?
---@return server.DatabaseConfig
function Loader.mongo_database(database_name, service_name, port)
    Loader.string_field(database_name, "database.name")
    if port ~= nil then
        Loader.integer_field(port, "database.port", 1, 65535)
    end
    return {
        host = "127.0.0.1",
        port = port or 27017,
        name = database_name,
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
    local trimmed = content:gsub("[\r\n]+$", "")
    assert(trimmed ~= "", string.format("服务器配置 %s 指向的密码文件为空", field))
    return trimmed
end

---从环境变量指向的密钥文件读取内容，去除末尾回车和换行；未设置时默认返回 nil。
---@param env_name string
---@param opts config.SecretFileOptions?
---@return string?
function Loader.secret_file(env_name, opts)
    Loader.string_field(env_name, "env_name")
    if opts ~= nil then
        assert(type(opts) == "table", "secret_file 选项必须是 table")
    end
    local field = (opts and opts.field) or env_name
    local path = Loader.env(env_name)
    if not path then
        if opts and opts.required then
            error(string.format("缺少服务器配置环境变量 %s", field))
        end
        return nil
    end
    return read_secret_file(path, field)
end

---构造 Redis 默认连接配置（单机默认 `127.0.0.1:6379`）。
---@param opts server.RedisConfig?
---@return server.RedisConfig
function Loader.redis(opts)
    local cfg = {
        host = "127.0.0.1",
        port = 6379,
        db = 0,
        service = "redis.base",
        keepalive_sec = 60,
        key_prefix = "",
    }
    if opts ~= nil then
        Loader.table_field(opts, "redis")
        merge(cfg, opts)
    end
    return cfg
end

---读取 Redis 环境变量覆盖。
---@return table?
function Loader.redis_env()
    local host = Loader.env("REDIS_HOST")
    local port = Loader.env_number("REDIS_PORT")
    local db = Loader.env_number("REDIS_DB")
    local username = Loader.env("REDIS_USERNAME")
    local password = Loader.secret_file("REDIS_PASSWORD_FILE", { field = "redis.password" })
    local raw_nodes = Loader.env("REDIS_CLUSTER_NODES")
    local key_prefix = Loader.env("REDIS_KEY_PREFIX")

    local cluster_nodes
    if raw_nodes ~= nil then
        cluster_nodes = {}
        for item in raw_nodes:gmatch("[^,]+") do
            local trimmed = item:match("^%s*(.-)%s*$")
            if trimmed ~= "" then
                cluster_nodes[#cluster_nodes + 1] = trimmed
            end
        end
    end

    if
        host == nil
        and port == nil
        and db == nil
        and username == nil
        and password == nil
        and cluster_nodes == nil
        and key_prefix == nil
    then
        return nil
    end

    return {
        host = host,
        port = port,
        db = db,
        username = username,
        password = password,
        cluster_nodes = cluster_nodes,
        key_prefix = key_prefix,
    }
end

---读取 MongoDB 环境变量覆盖。
---@return table?
function Loader.mongo_database_env()
    local host = Loader.env("MONGO_HOST")
    local port = Loader.env_number("MONGO_PORT")
    local username = Loader.env("MONGO_USERNAME")
    local password = Loader.secret_file("MONGO_ROOT_PASSWORD_FILE")
    if not host and port == nil and not username and not password then
        return nil
    end
    return {
        host = host,
        port = port,
        username = username,
        password = password,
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

---@param cluster table
local function validate_cluster(cluster)
    assert(
        cluster.auth == "none" or cluster.auth == "allowlist",
        "服务器配置 cluster.auth 必须是 none 或 allowlist"
    )
    if cluster.auth == "none" then
        assert(cluster.exposed == nil, "服务器配置 cluster.auth 为 none 时禁止配置 cluster.exposed")
    end
    if cluster.bind_host ~= nil then
        local bind_host = Loader.string_field(cluster.bind_host, "cluster.bind_host")
        assert(not bind_host:find("%s"), "服务器配置 cluster.bind_host 不能包含空白字符")
    end
    if cluster.port ~= nil then
        Loader.integer_field(cluster.port, "cluster.port", 0, 65535)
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

---@param redis table
local function validate_redis(redis)
    if redis.service == nil then
        redis.service = "redis.base"
    else
        Loader.string_field(redis.service, "redis.service")
    end
    if redis.cluster_nodes ~= nil then
        local nodes = Loader.table_field(redis.cluster_nodes, "redis.cluster_nodes")
        local count = #nodes
        assert(count >= 1, "服务器配置 redis.cluster_nodes 必须是非空数组")
        local total = 0
        for key in pairs(nodes) do
            total = total + 1
            assert(
                type(key) == "number" and key % 1 == 0 and key >= 1 and key <= count,
                "服务器配置 redis.cluster_nodes 必须是连续数组"
            )
        end
        assert(total == count, "服务器配置 redis.cluster_nodes 必须是连续数组")
        for index = 1, count do
            Loader.endpoint_field(nodes[index], "redis.cluster_nodes[" .. index .. "]")
        end
    else
        Loader.string_field(redis.host, "redis.host")
        Loader.integer_field(redis.port, "redis.port", 1, 65535)
    end
    if redis.db == nil then
        redis.db = 0
    else
        Loader.integer_field(redis.db, "redis.db", 0)
    end
    if redis.username ~= nil then
        Loader.string_field(redis.username, "redis.username")
    end
    if redis.cluster_nodes ~= nil then
        assert(redis.db == 0, "服务器配置 redis.cluster_nodes 集群模式仅支持 redis.db = 0")
        assert(
            redis.username == nil,
            "服务器配置 redis.cluster_nodes 集群模式暂不支持 redis.username（仅支持 password）"
        )
    end
    if redis.password ~= nil then
        Loader.string_field(redis.password, "redis.password")
    end
    if redis.keepalive_sec == nil then
        redis.keepalive_sec = 60
    else
        Loader.integer_field(redis.keepalive_sec, "redis.keepalive_sec", 0)
    end
    if redis.key_prefix == nil then
        redis.key_prefix = ""
    else
        assert(
            type(redis.key_prefix) == "string" and not redis.key_prefix:find("%s"),
            "服务器配置 redis.key_prefix 必须是无空白字符串"
        )
    end
end

---@param config server.BaseConfig
local function validate_base(config)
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
    if config.redis ~= nil then
        validate_redis(Loader.table_field(config.redis, "redis"))
    end
    local runtime = Loader.table_field(config.runtime, "runtime")
    runtime.control_dir = Loader.safe_absolute_path(runtime.control_dir, "runtime.control_dir"):gsub("/+$", "")
    assert(runtime.control_dir ~= "", "服务器配置 runtime.control_dir 不能是根目录")
    if runtime.debug_console_port ~= nil then
        Loader.integer_field(runtime.debug_console_port, "runtime.debug_console_port", 1, 65535)
    end
    if runtime.log_level == nil then
        runtime.log_level = "info"
    else
        local level = Loader.string_field(runtime.log_level, "runtime.log_level")
        assert(LOG_LEVELS[level], "服务器配置 runtime.log_level 必须是 debug、info、warn 或 error")
    end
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

    validate_base(config)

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
    local env = Loader.base_env()
    if type(schema) == "table" and schema.env then
        merge(env, schema.env(Loader))
    end
    return Loader.build(common, override, schema, env)
end

return Loader
