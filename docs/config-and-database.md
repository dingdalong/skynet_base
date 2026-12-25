# 配置加载、MongoDB 与 Redis 访问

本手册说明如何接入底座配置体系（`config.loader`），以及如何通过 `.database` 访问/扩展 MongoDB 服务、通过 `.redis` 访问 Redis 服务与分布式锁。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 配置合并、环境变量读取与字段校验 | `require("config.loader")` | [loader.lua](../src/lualib/config/loader.lua) |
| MongoDB 基础读写与子类继承基类 | `require("database.base")`（运行期注册为 `.database`） | [base.lua](../src/service/database/base.lua) |
| Redis 单机/集群基础服务与原子锁命令 | `require("redis.base")`（运行期注册为 `.redis`） | [base.lua](../src/service/redis/base.lua) |
| 基于 Redis 的 `<close>` 分布式锁守卫 | `require("helper.redis_lock")` | [redis_lock.lua](../src/lualib/helper/redis_lock.lua) |

---

## 一、配置体系与环境变量红线

### 怎么接入

每个独立节点在 `etc/cfg/` 下维护 3 个文件（如存在中间定制层，可由中间层包装 `config.loader` 并统一作为 `etc/cfg/init.lua` 入口）：

1. `etc/cfg/common.lua`：基于 `loader.defaults()` 组装默认配置，按需合入 `loader.mongo_database(database_name, service_name?, port?)`（默认端口 `27017`）与 `cluster` 配置段（`cluster.auth` 为必填项，见 [集群通信与网络层](network.md)）。
2. `etc/cfg/schema.lua`：提供 `env(loader)`、`normalize(config)`（可选）和 `validate(config, loader)`，只负责声明和校验**本项目自有配置段**。
3. `etc/cfg/init.lua`：一行 `return require("config.loader").load(require("etc.cfg.schema"))`。

配置合并顺序：`common` 默认值 → `SKYNET_CFG_OVERRIDE` 文件覆盖 → 环境变量覆盖 → `normalize` → 底座段校验 → 项目段校验。

### 可复用的校验器（都在 `loader.lua`）

- 环境变量读取：`env`、`env_number`、`secret_file(env_name, opts?)`（支持 `required`/`field`，自动去除末尾 `CRLF` 并拦截空密钥文件）、`cluster_peer`、`mongo_database_env`（支持 `MONGO_HOST`/`MONGO_PORT`/`MONGO_USERNAME`/`MONGO_ROOT_PASSWORD_FILE`）、`redis_env`（支持 `REDIS_HOST`/`REDIS_PORT`/`REDIS_DB`/`REDIS_USERNAME`/`REDIS_PASSWORD_FILE`/`REDIS_CLUSTER_NODES`/`REDIS_KEY_PREFIX`，空字符串自动视为 `nil`）；底座 `base_env()` 同时支持 `NODE_CONTROL_DIR`、`SKYNET_DEBUG_CONSOLE_PORT` 与 `SKYNET_LOG_LEVEL`。
- 类型与格式校验：`integer_field`、`string_field`、`table_field`、`boolean_field`、`endpoint_field`（`host:port`）、`safe_absolute_path`（禁 `..`）；`runtime.log_level` 默认 `"info"`，仅允许 `"debug"|"info"|"warn"|"error"`。
- 单元测试直接调用纯函数 `loader.build(common, override, schema, env)`，无需污染进程环境变量。

### 红线

- **`os.getenv` 与 `skynet.getenv` 只准出现在 `etc/cfg/` 和 `config.loader`**，业务服务一律通过 `require("etc.cfg")` 读取已校验配置。
- 底座公共配置段（`runtime`、`database`、`redis`、`worker_thread`、`cluster`）由 `config.loader` 统一校验，各项目不要重复写校验逻辑。

---

## 二、MongoDB 访问与子类扩展

### 常规读写（通过 `.database` RPC）

业务服务统一用 `rpc.call(".database", cmd, collection, ...)`（关键持久化用 `rpc.call_no_timeout`）调用基类命令：

- 查询：`find(collection, filter, opts_or_projection?)`（支持投影表或 `{ projection, sort, skip, limit }` 选项，其中 `sort` 仅接受空表、单键 map 或有序键数组，拒绝无序多键 map）、`find_one(collection, filter, projection?)`、`find_page(collection, filter, after?)`（按 `_id` 游标分页，单页上限 64 条或 1 MiB，避免超大 RPC 帧）。
- 写入与原子操作：`insert`、`replace_one`、`store_fields(collection, key, fields, opts?)`（默认 `upsert = true`，返回匹配/影响条数）、`update_fields(collection, filter, fields, opts?)`（默认 `upsert = false`，返回 `matched, modified`，适用于条件/CAS 更新）、`delete_one(collection, filter)`（校验非空 `filter` 且 `limit = 1`）、`delete_many(collection, filter)`（校验非空 `filter` 且 `limit = 0`，返回删除条数）、`find_and_modify(collection, opts)`（白名单校验 `query`/`sort`/`remove`/`update`/`new`/`fields`/`upsert`，`sort` 同样拒绝无序多键 map，并将 `bson.null` 归一化为 `nil`）；全部写入均内置 `writeConcern: { w = "majority", j = true, wtimeout = 10000 }`。

### 何时继承 `database.base`

基类默认 `initial_collection = nil`（仅校验连接与认证，不假定任何具体集合名）。当节点需要**预建集合/自定义索引**（唯一索引、TTL 索引）或**带校验的原子更新命令**时：

1. 在本项目（或中间层）新建 `src/service/database/init.lua`（或子类模块），通过 `setmetatable(class(), { __index = Base })` 继承 `database.base`，并用元表继承 `Base.commands`。
2. 覆盖 `initial_collection`，在 `init()` 中先调 `Base.init(self)` 再建集合与索引；可复用的保护方法（**不**加入 `Database.commands`）见 [base.lua](../src/service/database/base.lua) 中的 `ensure_collection`、`ensure_indexes(collection, indexes)`（使用 `bson.encode_order` 保证复合索引字段顺序确定，拒绝无序多键 map，支持 `unique`、`name`、`sparse`、`expireAfterSeconds` TTL、`partialFilterExpression` 与 `writeConcern`）、`write`、`get_collection`、`collect`。
3. 在项目 `etc/cfg/common.lua` 将 `database.service` 设为对应服务模块名（例如 `"database"`）。

### 避坑边界

- `Database:init()` 仅对 `mongo.client` 建连阶段包裹总时长 10 秒窗口的指数退避重试（200ms 起步、上限 1s，每次失败均记录已等待耗时 `elapsed_ms`，窗口耗尽后抛出最后一次错误），用于吸收 K8s NetworkPolicy 按 Pod IP 同步的启动空窗（见 [SB-006](../LESSONS.md#sb-006)）；剩余时长仅在两次尝试之间检查，单次 `mongo.client` 底层 `socketchannel` 本身无建连超时，`ensure_collection` 等后续步骤不包重试。
- 不要在日志里打印 MongoDB 原始报错详情（可能包含文档明文），基类只记录错误码。
- 写库超时（`base_error.timeout`）不代表未落盘：需要幂等设计或脏标记回读对账，切勿盲目假定失败。
- 副本集切主自愈（[SB-007](../LESSONS.md#sb-007)）：`Database:init()` 在业务库实例上统一包裹 `db.runCommand`（覆盖基类及子类全部读写与游标查询），命中 MongoDB 非主节点/切主错误码时通过 `socketchannel:changehost` 仅关闭当前底层 fd（保留副本集备份节点列表且不误关已重建的新主连接），使下一次请求自动重连并经 `ismaster` 切至新主库。

---

## 三、Redis 服务与 `<close>` 分布式锁

- **接入方式**：在节点 `etc/cfg/common.lua` 合并 `loader.redis(opts?)`，在 `schema.lua` 合入 `loader.redis_env()`，启动时 `instance:launch(config.redis.service, 1, nil, ".redis")`。
- **单机与集群透明切换**：配置 `redis.cluster_nodes`（`host:port` 数组）时自动启用 `skynet.db.redis.cluster`（配置校验强制集群模式 `db = 0` 且不接受 `username`，深合并覆盖数组时整表替换不残留旧节点），否则以单机 `skynet.db.redis` 连接；启动期强校验集群槽位表非空并复用驱动内部 `PING == "PONG"` 探活（失败即清理连接并 fail-fast），运行期 `ping()` 在集群模式下同样真实探活；集群模式下多键 `del` 与 `msetex` 均经集群客户端按键路由以规避 `CROSSSLOT` 并复用 `MOVED`/`ASK` 重定向，单机模式 `msetex` 保持 `pipeline` 批量写入；均支持全局 `key_prefix` 自动加前缀、周期 `keepalive_sec` 心跳保活与关服优雅断连。
- **原子分布式锁（`helper.redis_lock`）**：底层用 `SET key token NX PX ttl_ms` 抢锁，Lua 脚本比对 `token` 原子解锁/续期防误删他人锁；业务侧通过 `local guard <close>, err = RedisLock.acquire(key, ttl_ms)` 或 `RedisLock.with_lock(...)` 持有锁，清晰区分 `"locked"`（锁冲突）与 `"rpc_failed"`（Redis 不可用），异常退出时由 Lua 5.5 `<close>` 确定性解锁。
