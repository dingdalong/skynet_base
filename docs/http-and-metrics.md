# 内部 HTTP 服务、指标采集与日志分级

本手册说明如何在底座上搭建轻量内部运维 HTTP 端点（健康检查、Prometheus `/metrics`、运行期日志级别切换），以及全节点指标采集与渲染边界。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| HTTP 路由、`:param` 路径参数、404/405 区分与安全 URL/Query 解码 | `require("helper.http_router")` | [http_router.lua](../src/lualib/helper/http_router.lua) |
| 轻量内部 HTTP/1.1 服务端与 JSON/文本响应辅助 | `require("helper.http_server")` | [http_server.lua](../src/lualib/helper/http_server.lua) |
| Prometheus 指标注册、结构化导出、多源合并与文本渲染 | `require("helper.metrics")` | [metrics.lua](../src/lualib/helper/metrics.lua) |
| 单服务内建指标与日志分级命令 | `Service` 内建 `metrics`、`set_log_level` | [service.lua](../src/lualib/base/service.lua) |
| 全节点并行指标聚合与日志级别广播 | `Node:metrics`、`Node:set_log_level` | [node.lua](../src/lualib/base/node.lua) |
| 分级日志、动态切换与告警钩子 | `require("log")`：`debug`/`info`/`warn`/`error`/`set_level`/`set_alert_hook` | [log.lua](../src/lualib/base/log.lua) |

---

## 一、轻量内部 HTTP 服务（`helper.http_router` + `helper.http_server`）

面向内网/回环地址上的运维控制面（如 `/healthz`、`/metrics`、管理接口），默认监听 `127.0.0.1`：

- **路由与安全解码（`helper.http_router`）**：
  - `add(method, pattern, handler)` 与 `get`/`post`/`put`/`delete` 便捷方法；静态路径优先于 `:param` 动态段，自动区分 `404` 与 `405`（附排序后的 `Allow` 列表）。
  - 路径先按 `/` 分段再逐段做严格百分号解码（`%2F` 留在单段内，非法 `%ZZ` 返回 `400` 而不崩溃）；路径中 `+` 保留原义，仅 `parse_query` 将 `+` 视为空格。
- **连接与协议加固（`helper.http_server`）**：
  - 固定短连接并强制输出 `Connection: close`，同时剥离调用方传入的重复 `Connection`/`Content-Length`。
  - 拒绝重复 `Content-Length`（`httpd` 解析为 table）、负值/非数字 `Content-Length` 以及 `Transfer-Encoding` 与 `Content-Length` 冲突（返回 `400`）；超过 `max_body_bytes`（默认 1 MiB）返回 `413`。
  - 超过 `max_connections`（默认 64）或关服期间对未 `socket.start` 的连接使用 `socket.close_fd(fd)` 防止 OS 句柄泄漏；已 `starting`/`started` 的连接在读超时或 `server:close()` 时仅触发 `socket.shutdown(fd)`，由单一 `<close>` 守卫调用 `socket.close(fd)`。
  - 请求表保留 `raw_url`、`path`、`raw_query`、`query`、`headers`、`body`、`params`、`remote_addr`，便于上层直接按原文校验请求签名。
  - 提供静态辅助 `HttpServer.json_response`、`HttpServer.text_response` 与 `HttpServer.decode_json`（基于 `cjson.safe`，递归将 `cjson.null` 归一化为 `nil`）。

---

## 二、结构化指标采集与 Prometheus 渲染（`helper.metrics` + `Service` + `Node`）

- **注册、导出与单头合并（`helper.metrics`）**：
  - 支持 `Metrics:new(default_labels?)` / `Metrics.new(...)` / `Metrics(...)`；严格校验指标名（`^[A-Za-z_:][A-Za-z0-9_:]*$`）与标签名（`^[A-Za-z_][A-Za-z0-9_]*$`）。
  - `define(name, kind, help)` 支持 `counter`、`gauge`、`histogram`；`inc(name, labels?, delta?, help?)`（`counter`，增量须 `>= 0`）、`set(name, labels?, value, help?)`（`gauge`）、热路径直方图 `Metrics.new_histogram(bounds?)`（默认延迟桶 `Metrics.LATENCY_BUCKETS`）+ `Metrics.observe(state, value)`（O(桶数) 零分配）+ `set_histogram(name, labels?, state, help?)`（禁止保留标签 `le`）+ 耗时计时辅助 `Metrics.clock_start()` / `Metrics.clock_elapsed(started, scale)`（优先 `skynet.hpc()`，次选 `skynet.now()`）与 `export()`（返回纯 Lua 指标族数组，可直接经 RPC 传递）。
  - `Metrics.merge(exports_list)` 合并多份导出（或 `Metrics` 实例），校验同名指标类型一致、保留首个非空 `help`，同标签 `counter` 求和、`gauge` 取最新值、`histogram` 在桶边界一致时求和（不一致断言失败，交由 `Node:metrics` 按单服务异常隔离）。
  - `Metrics.render(families)` 输出标准 Prometheus 文本格式：每个指标族仅输出一次 `# HELP` 与 `# TYPE`，指标名与标签键确定性排序，直方图展开为累计 `_bucket{...,le="..."}`（含 `+Inf`）、`_sum` 与 `_count`，自动转义标签值并带尾部换行。
- **单服务与全节点聚合**：
  - `Service` 以 O(1) 统计 `skynet_service_commands_total`、`skynet_service_command_duration_seconds_sum`（未知命令归桶为 `__unknown__` 防止高基数爆炸）、`skynet_service_errors_total`、`skynet_service_active_commands`、`skynet_service_memory_bytes`，以及可选 `skynet_service_mqlen` / `skynet_service_tasks` / `skynet_service_cpu_seconds_total` / `skynet_service_messages_total`（绝不读取会重置内部标志的 `skynet.stat("endless")`）。
  - 业务服务可通过非让出的 `instance:metrics(service_label)` 钩子返回 `Metrics` 实例或导出数组，由框架自动合并；若服务在 `commands` 中显式声明 `metrics = true`，框架将让位给服务自定义命令。
  - `Node:metrics(context, opts?)` 分别按语义独立汇总进程级 `skynet_node_rss_bytes`（取自 Linux `/proc/self/status` `VmRSS`）与 `skynet_node_jemalloc_bytes`（仅在启用 jemalloc 且 `skynet.memory.total() > 0` 时上报，不与 RSS 混用同一指标名），并并行采集全节点已注册服务（默认 150 ticks 超时，短于外层 RPC 超时），自动跳过 `context.source` 避免节点内 HTTP 服务调用 `.main:metrics()` 时自调用死锁；对每个服务的导出在 `pcall` 内增量校验并合并，单个畸形、指标类型冲突或直方图桶边界不一致的服务仅记失败日志并标记 `skynet_service_up{service="..."} = 0`，不影响其余健康服务的全节点采集。
- **容器内健康检查（`deploy/healthcheck.lua`）**：
  - 运行镜像不安装 `curl`，健康检查统一使用底座自带 `bin/lua` + `luaposix` 执行 `deploy/healthcheck.lua <port> [path] [timeout_sec]` 探活本机 `/healthz`（2xx 返回 0，其余返回 1）。

---

## 三、分级日志与运行期动态切换

- `require("log")` 提供 `debug`（10）、`info`（20，默认）、`warn`（30）、`error`（40）四个级别，被过滤日志在 `string.format` 前直接短路；`log._state` 在热更新时复用同一表引用以保留运行期级别。
- 服务初始化时按 `params.log_level` → `etc.cfg.runtime.log_level`（对应环境变量 `SKYNET_LOG_LEVEL`）自动应用初始级别。
- 调用 `.main` 的 `set_log_level` 命令可先更新 `.main` 并并行广播到全节点已注册服务，返回 `{ level, updated, failed }`。
- 可通过 `log.set_alert_hook(fn)` 注册非让出告警钩子，在 `log.failure` 输出后触发（内置 `<close>` 防递归守卫并隔离钩子异常，钩子内严禁让出，建议仅 `skynet.send` 发往节点级告警聚合服务）。

---

## 四、容器 `/metrics`、标签与 stdout 日志暴露契约

底座仅负责暴露标准化可观测接口与日志格式，监控栈（Prometheus / Alertmanager / Loki / Grafana / Alloy 等）由外部独立基础设施部署维护。

- **容器自动发现标签**：
  - `skynet.metrics.port`（必填）：节点内部 HTTP admin 端口；
  - `skynet.metrics.path`（可选）：抓取路径，缺省 `/metrics`；
  - `skynet.node`（可选）：节点名称，缺省回退至容器/服务名。
- **网络与端口安全边界**：严禁将节点内部 admin 端口映射到宿主机或公网，也禁止带 `skynet.metrics.port` 的容器使用 `network_mode: host`；容器内服务可将 admin 绑定地址设为 `0.0.0.0`（默认仍为 `127.0.0.1`），由同机采集器通过容器内网 IP 抓取。
- **标准 stdout 日志格式**：Skynet 与业务服务不自行管理本地日志文件与轮转，统一经 `skynet.error` 输出到容器 stdout（行首格式 `[:%08x] ` 便于外部采集器折叠多行 Lua `stack traceback`），单行 `[audit]` / `[alert]` 标识供外部日志分类与分级保留。
