# 通用监控栈与接入约定

本手册说明底座 [deploy/monitoring/](../deploy/monitoring/) 提供的三层可观测性栈架构、Docker 管理约定、业务项目接入方式、告警与日志保留边界，以及不同宿主机平台的差异。

## 能力与目录入口

| 组件 / 文件 | 职责 | 路径 |
| --- | --- | --- |
| 中心监控栈（Prometheus / Alertmanager / Loki / Grafana） | 指标存储与告警计算、告警路由、日志存储与可视化 | [compose.center.yaml](../deploy/monitoring/compose.center.yaml) |
| 宿主机采集端（Grafana Alloy） | 每台宿主机唯一采集器：主机指标、容器指标、容器日志、自动发现 `/metrics` 与自身存活指标 | [compose.agent.yaml](../deploy/monitoring/compose.agent.yaml) · [config.alloy](../deploy/monitoring/alloy/config.alloy) |
| 镜像版本钉死清单 | 供 compose 与 `deploy/env-images.sh export` 共用 | [images.env](../deploy/monitoring/images.env) |
| 通用告警规则与单测 | Skynet 与主机/容器告警及 `promtool test rules` 用例 | [skynet.yml](../deploy/monitoring/prometheus/rules/skynet.yml) · [host.yml](../deploy/monitoring/prometheus/rules/host.yml) |
| 通用看板 | 「监控总览（默认首页）」「主机与容器」与「Skynet 节点」预置 Grafana 看板 | [overview.json](../deploy/monitoring/grafana/dashboards/overview.json) · [host-containers.json](../deploy/monitoring/grafana/dashboards/host-containers.json) · [skynet-node.json](../deploy/monitoring/grafana/dashboards/skynet-node.json) |
| 离线校验门禁 | 容器内 `--network none` 校验配置、规则单测、Alloy、Loki 与看板 JSON | [check.sh](../deploy/monitoring/check.sh) |

---

## 一、三层观测视图与部署角色

| 层次 | 关注内容 | 数据来源 |
| --- | --- | --- |
| 机器 / Docker | 主机 CPU、内存、磁盘空间/IO、网络；各容器 CPU、内存（对比上限）、文件系统、网络、重启次数、日志行数/秒 | Alloy 内置 `unix` 与 `cadvisor` exporter + Docker 日志流 |
| Skynet | 服务存活（`skynet_service_up`）、单服务 CPU Top、消息/秒、队列积压（`mqlen`）、协程数（`tasks`）、Lua 内存、进程内存、命令量/错误/平均耗时 | 底座 `Service` / `Node:metrics` 暴露的 `/metrics` |
| 业务层 | 各项目自定义业务吞吐、延迟直方图（p50/p95/p99）、存储积压与业务告警 | 上层项目在服务 `metrics()` 钩子中通过 `helper.metrics` 暴露 |

监控栈按两种部署角色拆分为独立 compose 文件，生产环境可分机部署，本地开发可在同机 `include` 联启：

- **中心端（`compose.center.yaml`）**：全局一套 Prometheus、Alertmanager、Loki、Grafana。**日常运维统一访问 Grafana 一个 Web 入口**（默认首页通过 `GF_USERS_HOME_PAGE` 直达「监控总览」看板，顶部导航串联所有带 `skynet` 标签的底座与项目看板、内置告警规则/静默管理与 Loki 日志流；Prometheus `/alerts` 与 Alertmanager 为底层辅助入口，Loki 为无网页界面的纯 HTTP 日志 API，根路径 `/` 固定返回 404，探活使用 `/ready`）。Prometheus 开启 `--web.enable-remote-write-receiver` 仅接收推送、不主动抓目标（未启用 `--web.enable-lifecycle`，重载配置请发送 `SIGHUP`），并配置时间与体积双上限防写满磁盘；监听绑定地址默认 `127.0.0.1`，多机部署时通过 `CENTER_BIND_HOST`（或按服务分别设置 `PROMETHEUS_BIND_HOST` / `LOKI_BIND_HOST` / `ALERTMANAGER_BIND_HOST` / `GRAFANA_BIND_HOST`）改为内网网卡 IP 并配合安全组放行；`GRAFANA_ADMIN_PASSWORD` 为必填项（未配置即启动失败，无默认弱口令）。Alertmanager 默认配置空接收器 `"null"`（按 `alertname` 与 `instance` 分组，`critical` 抑制同维度 `warning`，`CollectorDown` 按 `host` 抑制该主机上的 `TargetMissing`），后续接入飞书/钉钉只需替换接收器配置。
- **采集端（`compose.agent.yaml`）**：每台跑 Docker 的宿主机（包括业务机、数据库机与监控中心机自身）部署一个独立 Alloy 容器。采用 `network_mode: host`、`pid: host` 与 `cgroup: host`（确保 Linux cgroup v2 宿主机上内置 cAdvisor 能读取同机容器指标），只读挂载宿主机 `/`、`/proc`、`/sys`、`/var/lib/docker` 与 `/var/run/docker.sock`（加具名卷保存指标 `remote_write` WAL 与容器日志读取位点），自身 HTTP 端口仅监听 `127.0.0.1`；通过环境变量 `PROMETHEUS_REMOTE_WRITE_URL` 与 `LOKI_PUSH_URL` 指向中心端。

> **安全边界**：挂载 `/var/run/docker.sock` 权限等价宿主机 root，因此 Alloy 按可信基础设施管理——镜像版本在 `images.env` 钉死，除上述只读挂载与自身状态卷外不增加额外宿主机挂载。

---

## 二、业务项目接入约定

### 1. 容器标签自动发现 `/metrics`

业务节点无需在 Prometheus 维护静态目标列表，只需为运行容器声明 Docker 标签：

- `skynet.metrics.port`（必填）：节点内部 HTTP admin 端口；
- `skynet.metrics.path`（可选）：抓取路径，缺省 `/metrics`；
- `skynet.node`（可选）：节点名称，缺省回退至 `com.docker.compose.service` 或容器名。Alloy 会自动将指标 `instance` 标签合成 `<host>/<node>`（并保留独立 `host`、`node`、`container` 标签），天然隔离多机同名节点，避免告警分组与看板聚合撞车。

Alloy 通过 Docker socket 解析容器内网 IP 并拼接 `<container_ip>:<port>` 直接抓取（业务节点默认接入单一网络；若单容器挂接多个 Docker 网络，须在 Alloy 发现规则中按目标网络名过滤以免产生重复目标）。**严禁将 admin 端口映射到宿主机或公网，也禁止带 `skynet.metrics.port` 的服务使用 `network_mode: host`**（由 [check.sh](../deploy/monitoring/check.sh) 对 `docker compose config --format json` 展开后的结果强制拦截）；容器内服务可将 admin 绑定地址设为 `0.0.0.0`（默认仍应为 `127.0.0.1`）以允许同机 Alloy 通过容器内网 IP 访问。告警方面，`TargetDown` 覆盖运行中容器 `/metrics` 不可达，`TargetMissing` 覆盖容器停止或退出后目标从 Docker 发现中消失的场景（仅在宿主机 Alloy 仍在汇报 `alloy_build_info` 时触发，且 Alertmanager 侧由 `CollectorDown` 按 `host` 兜底抑制同主机 `TargetMissing`；**主动下线或改名节点时请在 Alertmanager/Grafana 为对应 `instance` 添加 24 小时静默**）。

### 2. 挂载项目规则目录与看板目录

业务项目的 compose 文件 `include` 底座 `compose.center.yaml` 与 `compose.agent.yaml`，并通过环境变量注入两个只读目录（Compose `include` 下相对路径以 `deploy/monitoring/` 为基准解析）：

- `PROJECT_PROMETHEUS_RULES_DIR`：指向项目规则目录（仅放规则 `*.yml` 文件；`promtool test rules` 单测 `*.test.yml` 独立放在同级 `tests/` 目录，避免被 Prometheus `rule_files` 通配符误加载）；
- `PROJECT_GRAFANA_DASHBOARDS_DIR`：指向项目 Grafana 看板 JSON 目录（看板数据源统一引用预置 UID `prometheus`、`loki`、`alertmanager`）。

项目门禁直接调用 `sh server/skynet_base/deploy/monitoring/check.sh <项目监控目录>`，在同一 `--network none` 流程中一并校验底座与项目规则、单测、看板 JSON 与 compose 配置。

### 3. 日志流与保留策略

- **统一走 stdout 与多行堆栈合并**：Skynet 与业务服务不自行管理本地日志文件与轮转，统一经 `skynet.error` 输出到容器 stdout，由 Docker `json-file` 驱动落盘并轮转；Alloy 对带 `skynet.metrics.port` 的容器启用 `stage.multiline`（按 Skynet 行首 `[:%08x] ` 折叠多行 Lua `stack traceback` 为单条日志），对 `loki.write` 配置无限退避重试（`max_backoff_retries = 0`，背压暂停推进上游读取位点，Loki 恢复后继续补齐），并同时配两条告警防静默失联：`AlloyLogPushRetrying`（`loki_write_batch_retries_total` 连续 10 分钟增长，覆盖 Loki 停机/卡死或跨机断网）与 `AlloyLogEntriesDropped`（`loki_write_dropped_entries_total` 出现任何增长立即报 `critical`）。若 Alloy 自身重启或 Loki 宕机时间超出宿主机日志轮转容量，仍可在宿主机 `docker logs` / 轮转文件核查未覆盖日志。
- **有界标签**：Alloy 仅提取 `instance`（宿主机标识，避免多机同名容器流冲突）、`container`、`compose_service` 与三值 `kind`（`audit`、`alert`、`log`，按行首 `[audit]` / `[alert]` JSON 标识分类），严禁引入高基数标签。
- **分级保留**：Loki 默认普通日志保留 7 天，审计日志（`{kind="audit"}`）通过 `retention_stream` 单独保留 90 天；宿主机 Docker 日志轮转总容量（`max-size × max-file`）须覆盖 Loki 可能中断的最长恢复窗口。

---

## 三、Docker 管理与生产宿主机约定

- **日志轮转**：所有服务使用统一 `json-file` 轮转配置（`max-size` / `max-file`）；生产宿主机建议在 `/etc/docker/daemon.json` 设置全局默认：
  ```json
  {
    "log-driver": "json-file",
    "log-opts": {
      "max-size": "50m",
      "max-file": "5"
    }
  }
  ```
- **健康检查**：所有提供 HTTP 健康端点的服务必须配置 `healthcheck`；Skynet 业务镜像不装 `curl`，统一使用 `../skynet_base/bin/lua ../skynet_base/deploy/healthcheck.lua <port>` 探活本机 `/healthz`。
- **资源边界与持久化**：监控组件与业务容器按环境设置 `mem_limit`（否则 `ContainerMemoryNearLimit` 不会对该容器生效）；状态数据一律使用具名卷。
- **离线环境**：`deploy/env-images.sh export` 自动读取 `deploy/monitoring/images.env` 并随预制环境镜像一并打包导出，供无网内网导入。

---

## 四、平台差异（Linux 与 macOS）

- **Linux 生产/测试宿主机**：全部能力原生生效；Alloy 以 `network_mode: host` 直接访问 Docker bridge 上的容器内网 IP。
- **macOS（Docker Desktop / OrbStack）**：
  - 宿主机指标采集的是 Docker Linux 虚拟机，而非 macOS 本机硬件；
  - 若某些 Docker Desktop 网络模式下 `network_mode: host` 无法直达 bridge 容器 IP，可在本地开发覆盖中改为让 Alloy 加入 compose 网络并通过容器名/内网 IP 抓取。
