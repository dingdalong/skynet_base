# Skynet Base 通用运行经验

下一编号：SB-010

本文件仅记录纯 Skynet / Lua 运行时、Cluster 通信与通用 K8s 网络层面的隐蔽踩坑；业务层经验留在各上层业务仓库中。

<a id="sb-001"></a>

### SB-001 Skynet Cluster 大小包并发发送须统一经 `socket.lwrite = socket.write` 保序

Skynet 默认将大包拆帧走 `lwrite` 低优先级队列、小包走 `write` 高优先级队列，同一集群连接上大小包交错发送时会在底层乱序抵达。底座在 `clusteragent` 与 `clustersender` 启动时统一将 `socket.lwrite = socket.write` 强制走同一写队列，并在单测中验证大小包并发发送顺序一致。 [clusteragent.lua](src/clusteragent.lua)、[clustersender.lua](src/clustersender.lua)、[cluster_order_spec.lua](tests/unit/cluster_order_spec.lua)

Verified · Seen: 1× (2026-12-08)

<a id="sb-002"></a>

### SB-002 Skynet `clustersender` 关闭断连对端前须先 `socket.shutdown`

K8s Pod 被强杀后 Linux `conntrack` 不一定发 TCP RST，旧连接会停留在 `ESTABLISHED` 且滞留未确认发送缓冲；Skynet `socket.close` 在发送缓冲非空时不会触发 `SKYNET_SOCKET_TYPE_CLOSE`，导致 `changenode` 死锁。须在 `clustersender` 中包装 `socket.close` 先调用 `socket.shutdown` 走 `force_close`，并用单测与容器强杀重建验证。 [clustersender.lua](src/clustersender.lua)、[cluster_order_spec.lua](tests/unit/cluster_order_spec.lua)

Verified · Seen: 1× (2026-12-08)

<a id="sb-003"></a>

### SB-003 K8s ClusterIP 0-endpoint 会令 `conntrack` 卡死 `connect()`，须限集群建连超时

K8s Service 暂无后端时首包 `SYN` 会生成未 DNAT 的 `conntrack` 条目，`kube-proxy` 返回的 `ICMP Port Unreachable` 在 Linux `SYN_SENT` 阶段属软错误，后续重试复用同一五元组跳过 `nat/PREROUTING` 卡死约 127 秒。`clustersender` 须对 `socket.open` 加有界超时（超时调 `driver.shutdown` 换源端口重试），并在集群部署侧为关键内部 Service 开启 `publishNotReadyAddresses: true`。 [clustersender.lua](src/clustersender.lua)、[cluster_order_spec.lua](tests/unit/cluster_order_spec.lua)

Verified · Seen: 1× (2026-12-08)

<a id="sb-004"></a>

### SB-004 禁止在 Skynet 服务中对子进程管道调用 `skynet.socket.bind(fd)`

Skynet `socket_server.c` 的 `bind_socket` 将 fd 标为 `SOCKET_TYPE_BIND` 以跳过 `force_close` 里的 `close(fd)`，但管道收到 EOF 时 `forward_message_tcp` 调用 `close_read` 会把类型改写为 `SOCKET_TYPE_HALFCLOSE_READ`，后续 `socket.close(sid)` 触发 `force_close` 仍会执行 `close(s->fd)`；此时若 Lua 再调用 `unistd.close(fd)` 就会双关并误杀并发连接（报 `close socket:: Bad file descriptor` / `invalid socket` / 对端 `SIGPIPE` 141），而不调用又会在纯 `EPOLLHUP` 路径泄漏 fd。Skynet 内读取外部子进程管道须设为 `O_NONBLOCK` 直接用 `unistd.read` 配合 `skynet.sleep(1)` 排空，并由 `<close>` 守卫单次关闭。 [helpers-native-and-testing.md](docs/helpers-native-and-testing.md)

Verified · Seen: 1× (2026-12-09)

<a id="sb-005"></a>

### SB-005 Skynet `ltls.c` 不校证书且域名建连在网络线程同步阻塞 DNS

Skynet 内置 `ltls.c` 客户端默认未校验服务端 TLS 证书（存在中间人风险），且 `socket_server.c` 对域名建连会在唯一的网络线程中执行同步 `getaddrinfo` 阻塞 DNS 解析，慢 DNS 会直接卡住整节点网络吞吐。对域名发起 `socket.open` 前须统一经 `helper.dns.resolve` 异步解析为纯 IP（兼顾 `hosts`、`search`/`ndots`、末尾点剥离与有界超时），TLS 证书与主机名校验仍由业务项目自行负责（保留原域名作 SNI 与证书比对）或交由可信出口代理。 [dns.lua](src/lualib/helper/dns.lua)、[helpers-native-and-testing.md](docs/helpers-native-and-testing.md)

Verified · Seen: 1× (2026-12-12)

<a id="sb-006"></a>

### SB-006 K8s 新 Pod 启动撞上 NetworkPolicy 按 Pod IP 同步空窗，须对 `Database:init` 建连做有界重试

在启用了 `kube-router` NetworkPolicy 的 K8s 集群中，放行规则按 Pod IP 下发，无论策略本身是否早已存在，每个新建或重建的 Pod 获得新 IP 后都存在数百毫秒规则同步空窗；Skynet 节点启动极快，首个对外连接（`database.base` 的 `mongo.client`）直接建连会收到 `Connection refused` 并令容器重启一次（`RESTARTS: 1`）。`Database:init` 须仅对 `mongo.client` 包裹 10 秒总窗口的指数退避重试（仅在两次尝试之间检查剩余时长，记录每次失败与已等待耗时），`ensure_collection` 等后续步骤不包重试，并用单测及不改策略直接删除重建 Pod 验证 `RESTARTS: 0`。 [base.lua](src/service/database/base.lua)、[database_base_spec.lua](tests/unit/database_base_spec.lua)、[config-and-database.md](docs/config-and-database.md)

Verified · Seen: 1× (2026-12-21)

<a id="sb-007"></a>

### SB-007 Skynet `mongo` 驱动在副本集切主后不主动重连，须在 `database.base` 遇非主错误码重置底层通道

Skynet `skynet.db.mongo` 仅在 `socketchannel` 建连认证回调 `mongo_auth` 中执行一次 `ismaster` 寻主并刷新备份主机列表；MongoDB 副本集发生计划内切主（如 `rs.stepDown()`）时旧主降级为从库但 TCP 长连接不一定断开，后续所有读写会持续打向旧主返回 `10107 (NotWritablePrimary)` 等错误码而永不重连恢复。`database.base` 在初始化阶段对当前库实例包裹 `db.runCommand`（统一覆盖基类与子类全部读写及游标命令），一旦响应顶层 `code`、`writeConcernError.code` 或 `writeErrors[].code` 命中 MongoDB SDAM 非主/切主/停机错误码（`91/189/10058/10107/11600/11602/13435/13436`），在核对底层 `channel.__sock` 未被并发请求替换为新连接后调用 `channel:changehost(host, port)` 仅关闭当前 fd（绝不调用会永久置 `__closed` 的 `disconnect`/`close`），使下一次请求自动重连并经 `ismaster` 切往新主库。 [base.lua](src/service/database/base.lua)、[database_base_spec.lua](tests/unit/database_base_spec.lua)、[config-and-database.md](docs/config-and-database.md)

Verified · Seen: 1× (2026-12-25)

<a id="sb-008"></a>

### SB-008 跨协程 `socket.close(fd)` 与无长度 `socket.read(fd)` 存在边界 `DATA` 挂死竞态

Skynet `socket.read(fd)`（无 `sz` 参数）不像带 `sz` 分支那样检查 `s.closing`；当超时定时器、关服或其他协程调用 `socket.close(fd)` 发出 `driver.close` 并挂起于 `s.closing` 时，若在 `CLOSE` 抵达前恰有一段边界 `DATA` 唤醒读协程，读协程只将关闭协程入队而不让出便返回数据；若读循环未检查本地关闭守卫就再次调用无长度 `socket.read(fd)` 挂起，随后关闭协程恢复并清空 `socket_pool[fd]`，读协程将永久挂死并泄漏连接槽位。跨协程中断读协程须统一使用 `socket.shutdown(fd)`，由读协程自身在退出/清理路径执行唯一一次 `socket.close(fd)`（若必须跨协程调 `socket.close` 则须维护本地 `fd_closing` 守卫并在读循环入口与每次读返回后立刻检查退出）。 [http_server.lua](src/lualib/helper/http_server.lua)

Verified · Seen: 1× (2026-12-26)

<a id="sb-009"></a>

### SB-009 Skynet RPC 打包会剥离表元表，同进程跨服务传空 JSON 数组须用 `cjson.empty_array`

Skynet `lua-seri.c` 序列化表时不保留 metatable；若上游服务给空表贴 `cjson.empty_array_mt` 再经本节点 RPC 交给下游服务调用 `cjson.encode`，下游收到的仍是无元表的普通空表并被编码为 JSON 对象 `{}` 而非 `[]`，导致强类型调用方反序列化失败。同进程跨服务传递空 JSON 数组须在对外返回边界使用 `cjson.empty_array` 占位值（进程内静态 C 地址 lightuserdata，`lua-seri.c` 原样透传且同进程跨 VM 指针恒等），并直接验收下游输出的原始 JSON 文本；该占位值为进程内指针，**严禁经 Cluster 跨节点传递**。 [lua-seri.c](3rd/skynet/lualib-src/lua-seri.c)、[lua_cjson.c](3rd/lua-cjson/lua_cjson.c)

Verified · Seen: 1× (2026-12-26)
