# 现场排障手册（看板与控制台联动）

本手册按四类常见线上症状（「卡了」「慢了」「内存涨了」「磁盘满了」），给出「先看哪块看板 → 再用哪个现场命令定位」的标准排查顺序。关于节点 `/metrics`、容器标签与日志暴露契约见 [内部 HTTP 服务、指标采集与日志分级](http-and-metrics.md)；监控栈（Prometheus / Alertmanager / Loki / Grafana / Alloy）由外部独立基础设施仓库部署维护。

## 控制台入口

在目标节点容器内（或已开放本地回环端口的宿主机上）使用底座内置客户端（基于 `bin/lua` + `luaposix`，无需安装 `nc` 或 `curl`）：

```bash
# 单次命令（端口默认读 SKYNET_DEBUG_CONSOLE_PORT）
../skynet_base/3rd/skynet-console/bin/skynet-console -p 18000 top cpu 1
../skynet_base/3rd/skynet-console/bin/skynet-console -p 18000 diagnose

# 按秒持续刷新或进入交互式 REPL
../skynet_base/3rd/skynet-console/bin/skynet-console -p 18000 -w 2 top mqlen 1
../skynet_base/3rd/skynet-console/bin/skynet-console -p 18000
```

> `skynet_console` 仅监听 `127.0.0.1` 且不提供 `kill` 等破坏性命令；单服务过载隔离：Skynet 中 `debug` 协议与业务消息共享服务 FIFO 信箱，因此 `list` 仅读 `.launcher` 内存表加尽力而为短超时名称映射、绝不触碰业务服务信箱；`top` / `stat` / `mem` / `diagnose` 直接由控制台并发带超时探测（绕过 `.launcher STAT/MEM` 扇出），`top` 与 `diagnose` 对 `STAT` 已无响应的服务跳过后续 `MEM` 与 `TASK` 探测并置顶标为 `no response`（本身即是过载/卡死信号）。只有当节点全部 Skynet 工作线程同时被同步死循环占满时，控制台与 `.launcher` 才会一起停顿，此时可直接结合宿主机容器日志（Loki）中的 `skynet_monitor` 死循环告警定位。需要提工单或留存现场时，优先执行 `diagnose` 一次性抓取完整快照。

---

## 一、症状：服务「卡了」（无响应 / 队列堆积 / 请求超时）

1. **先看看板**：
   - 打开「Skynet 节点」看板：检查「节点抓取状态」「服务存活（`skynet_service_up`）」「服务消息队列积压（`mqlen`）」「服务 CPU Top」与「挂起协程数（`tasks`）」。
   - 打开「主机与容器」看板：排除宿主机 CPU 打满或容器被重启（`ContainerRestarted`）。
2. **现场控制台定位**：
   - 运行 `top mqlen 1` 或 `top cpu 1`：无响应服务会自动置顶并标为 `no response`，高积压或单核打满（接近 `100%`）的服务排在前列。
   - 对积压或可疑服务运行 `task <addr>` 查看挂起协程栈，区分「死循环/重计算占满单核」与「外部 RPC/DB 阻塞导致协程堆积」。
   - 运行 `ping <addr>` 确认服务是否还能响应控制消息；运行 `netstat` 检查是否有连接 `WBUF`（写缓冲）异常暴涨。
   - 一次性留存现场：`diagnose`（自动汇总 top 快照、无响应/积压服务的协程栈、内存和网络摘要）。

---

## 二、症状：请求「慢了」（长尾耗时升高 / p99 飙升）

1. **先看看板**：
   - 打开业务总览看板（如业务请求 p50/p95/p99 与数据库读写 p99 面板），确认是**单类消息慢**、**某单节点慢**还是**下游数据库/外部 HTTP 慢**。
   - 打开「Skynet 节点」看板：对比「服务 CPU Top」「命令调用速率」「命令平均耗时」和 `mqlen`，判断服务是否处于排队等待。
   - 打开「主机与容器」看板：检查宿主机磁盘 IO 与网络吞吐是否出现尖峰。
2. **现场控制台与日志定位**：
   - 用 `top cpu 1` 与 `top msg 1` 确认是否存在热点服务单核接近饱和（Skynet 单服务最多占用 1 个核）。
   - 用 `task <addr>` 抽查慢服务正在等待的协程调用栈（常见为慢查询、慢外部 HTTP 或同主键串行队列排队）。
   - 到 Grafana Explore 查 Loki：`{compose_service="<节点>", kind="alert"}` 与对应时间段业务日志，核对是否有超时、重试或告警事件。

---

## 三、症状：内存「涨了」（容器逼近上限 / OOM 重启）

1. **先看看板**：
   - 打开「主机与容器」看板：看「容器内存工作集」「容器内存对比上限」与「容器重启次数」，确认是单容器上涨还是整机内存紧张（`HostMemoryLow`）。
   - 打开「Skynet 节点」看板：对比「进程 C 内存 / RSS」与「节点 Lua 总内存」以及「各服务 Lua 内存」：
     - 若某服务 Lua 内存持续走高 → Lua 侧表/缓存/队列泄漏或未设上限；
     - 若 Lua 内存平稳但进程 RSS / C 内存持续上涨 → C 扩展、消息队列缓冲或网络缓冲泄漏。
2. **现场控制台定位**：
   - 运行 `mem` 按 Lua 内存降序定位大户；必要时执行一次 `gc` 观察可回收量，区分「GC 尚未触发的临时垃圾」与「真正持续持有的对象」。
   - 运行 `cmem` 查看进程 RSS / `VmSize`（启用 jemalloc 时可同时看分服务 C 内存与 `profactive` / `dumpheap`）。
   - 运行 `netstat` 检查连接数与写缓冲 `WBUF`，运行 `stat` 检查是否存在未消费的 `mqlen` 或持续增长的 `task` 协程数。

---

## 四、症状：磁盘「满了」（`HostDiskSpaceLow` 告警）

1. **先看看板**：
   - 打开「主机与容器」看板：确认告警宿主机和挂载点（如 `/`、`/var`、`/data`），重点查看「各容器日志行数/秒（Loki）」与「容器文件系统占用」，迅速揪出异常刷日志或写爆可写层的容器。
   - 检查监控中心机自身：确认 Prometheus（已设时间+体积上限）与 Loki（普通日志 7 天、审计日志 90 天）所在卷是否在预期内。
2. **宿主机命令核查与处置**：
   - 执行 `docker system df` 与 `docker system df -v` 查看镜像、停止容器、构建缓存与数据卷占用；
   - 执行 `du -sh /var/lib/docker/containers/*/*-json.log 2>/dev/null | sort -hr | head` 核对单容器 JSON 日志体积（若 Docker `data-root` 已迁至其他目录，将 `/var/lib/docker` 替换为实际目录，确认日志轮转已生效）；
   - 若定位到某服务刷错误日志，先通过日志级别接口或修复根因止血，再按需清理无用旧镜像或构建缓存（`docker image prune` / `docker builder prune`，**切勿误删数据库与监控数据卷**）。
