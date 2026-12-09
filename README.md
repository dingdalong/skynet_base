# Skynet 服务端模板（`server_template`）使用与部署指南

`server_template` 是本仓库所有服务端节点（`gateway`、`app_center`、`sandbox_manager`、`agent` 及后续新业务应用）共用的运行底座与开发框架。

把它想象成一套**带水电和安检的精装毛坯房**：Skynet 运行时、Lua 5.5 扩展、Protobuf 协议编解码、MongoDB 基类、服务注册/心跳/通知队列、单阶段优雅关服、不停服热修、非阻塞子进程与测试脚手架都已经装好；开发新节点时，只需按约定放进协议、业务服务和配置即可。

> - 服务端通用规范见 [服务端规范](../AGENTS.md)、[服务端编码与协作规范](../编码与协作规范.md) 和 [服务端隐式约定](../隐式约定.md)。
> - 面向 AI 编程 Agent 的自动检索、归属决策与定期整合引导见 [.agents/skills/skynet-server-template/SKILL.md](../../.agents/skills/skynet-server-template/SKILL.md)。

---

## 一、专题手册导航（去哪查、怎么查）

详细的模块入口、推荐开发模式与避坑边界按主题拆在 `docs/` 下（不重复抄写源码细节，命中模块后直接读对应源码）：

| 主题手册 | 你要做什么时看它 |
| --- | --- |
| [开发模式、目录归纳与热修规范](docs/patterns.md) | 查运行目录入口、决定代码放本地还是进模板、扩展 `preload/luaext`、选 `class()` 还是纯模块、写 Sumneko 注释、遵循热更新编码规范 |
| [服务生命周期、应用端点与节点内 RPC](docs/service-and-rpc.md) | 写新 Skynet 服务、接业务应用 Actor（`app_host`/`.app_endpoint`）、节点内 `rpc.call*` 与并发重入防护 |
| [配置加载与 MongoDB 访问](docs/config-and-database.md) | 接入 `config.loader` 配置与环境变量校验、通过 `.database` 读写 MongoDB 或继承 `database.base` 建索引 |
| [网络帧、协议编解码、集群与 K8s 编排](docs/network-and-k8s.md) | 查二进制帧/分片/Protobuf 协议、跨节点集群白名单与断连重连、或使用控制面 `k8s/*` 编排工具 |
| [通用工具库、原生 C 扩展与测试脚手架](docs/helpers-native-and-testing.md) | 查 `helper/*`（加密/哈希/子进程/服务池）、共享 C 模块、构建校验脚本、`testkit/*` 与 `project.mk` |

---

## 二、模板镜像分层与构建命令

模板通过多阶段 [Dockerfile](Dockerfile) 产出 5 个标准镜像目标：

```mermaid
flowchart LR
    SRC["server_template 源码与 C 核心"] --> BUILD["build 镜像 (编译期)"]
    BUILD --> RUNTIME["runtime 镜像 (独立节点底座)"]
    BUILD --> DEV["dev 镜像 (单测与集成测试)"]
    BUILD --> FMT["formatter 镜像 (LuaLS / clang-format)"]
    RUNTIME --> APP["app 镜像 (业务应用底座)"]
    APP --> BIZ["业务应用镜像 (echo / agent 等)"]
    RUNTIME --> CORE["平台节点镜像 (gateway / app_center 等)"]
    BIZ --> CHECK["构建期三检: 协议 + 模块冲突 + 版本盖章"]
    CHECK --> DEPLOY["推私仓 -> appctl submit -> 审批部署到 K8s"]
```

| 镜像目标 | 本地镜像名 | 用途 |
| --- | --- | --- |
| `build` | `skynet-server-template-build:local` | 编译 Skynet、Lua 5.5 与公共 C 扩展；派生项目编译自有 `.so` 时的编译基镜像 |
| `runtime` | `skynet-server-template-runtime:local` | 平台级独立节点（`gateway`、`app_center`、`sandbox_manager`）的运行底座 |
| `app` | `skynet-server-template-app:local` | 业务应用节点的开箱底座，预置 `/opt/skynet/server/app`、`app_main`、`app_endpoint` 与默认 `etc/app` |
| `dev` | `skynet-server-template-dev:local` | 携带 Busted 等测试依赖，用于模板与各派生项目的离线单元测试与集成测试 |
| `formatter` | `skynet-agent-server-formatter:local` | 统一提供 LuaLS 与 `clang-format` 格式化检查 |

```bash
make -C server/server_template images          # 构建 build / runtime / app 基础镜像
make -C server/server_template dev-image       # 构建开发测试镜像
make -C server/server_template formatter-image # 构建格式化镜像
```

---

## 三、两种接入上手路径

### 路径 A：接入业务应用（推荐，基于 `skynet-server-template-app`）

最简业务应用直接复用 `app` 镜像里的 `/opt/skynet/server/app` 与内置 `app_main`，只需提供四件套：

1. 协议文件（如 `my_app.proto`）：对外 `*Req`/`*Res`/`*Ntf` 以 `app_id` 的 PascalCase 开头且 `Req`/`Res` 成对。
2. 业务 Actor（`src/service/<app_module>/init.lua`，`app_id` 连字符转下划线）：实现 `handle_request` 与 `drain`，详见 [服务与 RPC 手册](docs/service-and-rpc.md)。
3. 纯三段式 `VERSION`（如 `1.0.0`）与可选 `/opt/skynet/deploy.json`（及可选客户端包 `/opt/skynet/client/`）。
4. `Dockerfile`（参照 `server/server_template/Dockerfile` 中的 `echo-fixture`）：

```dockerfile
ARG TEMPLATE_APP_IMAGE=skynet-server-template-app:local
FROM ${TEMPLATE_APP_IMAGE} AS my-app
ENV APP_SCHEMA=my_app.proto APP_INSTANCES=1
COPY my_app.proto ../../common/proto/
COPY src/service/my_app/init.lua ./src/service/my_app/init.lua
COPY deploy/deploy.json /opt/skynet/deploy.json
COPY VERSION ./VERSION
RUN ../server_template/bin/lua ../server_template/deploy/check_protocol.lua my-app my_app.proto \
    && ../server_template/bin/lua ../server_template/deploy/check_modules.lua \
    && sh ../server_template/deploy/stamp-version.sh VERSION
USER 65532:65532
```

> 需要自有配置段、自定义 MongoDB 索引或自有 C 扩展时（如 `server/agent`），可从 `TEMPLATE_BUILD_IMAGE` 编译 `.so`、在 `TEMPLATE_APP_IMAGE` 切换独立 `WORKDIR /opt/skynet/server/<app>`，自建 `etc/config` 与 `etc/cfg/`，并在 `src/main.lua` 调用 `require("app_host").start()`。

### 路径 B：开发独立平台节点（基于 `skynet-server-template-runtime`）

适用于需要自管监听端口或平台职责的节点（参照 `server/gateway`、`server/app_center`、`server/sandbox_manager`）：

1. 在 `etc/config` 设置 `template_root = "../server_template/"` 并 `include "../../server_template/etc/config.path"`。
2. 在 `etc/cfg/` 基于 `config.loader` 组合默认段并校验自有配置段，详见 [配置与数据库手册](docs/config-and-database.md)。
3. 在 `src/main.lua` 调用 `require("node").init(function(node) ... end)` 拉起各服务。
4. `Dockerfile` 以 `FROM ${TEMPLATE_RUNTIME_IMAGE}` 为基础，构建期执行 `check_modules.lua`（有对外协议加 `check_protocol.lua`）与 `stamp-version.sh`。

---

## 四、构建、部署与日常运维

### 1. 构建期三步强校验

| 脚本 | 检查内容 |
| --- | --- |
| `../server_template/bin/lua ../server_template/deploy/check_protocol.lua <app_id> <schema>` | 校验 Protobuf 可加载、无短名/哈希冲突、对外前缀与 `Req`/`Res` 配对 |
| `../server_template/bin/lua ../server_template/deploy/check_modules.lua` | 校验项目与模板之间无同名 Lua 模块冲突 |
| `sh ../server_template/deploy/stamp-version.sh VERSION` | 校验 `VERSION` 为 `X.Y.Z` 并追加镜像内容 12 位摘要 |

### 2. `/opt/skynet/deploy.json` 可用字段

业务应用通过镜像内只读文件 `/opt/skynet/deploy.json` 声明运行能力（未提供时按默认 512 MiB、禁公网出网、无卷、无参数、无沙盒启动）：

| 字段 | 可用值与约束 |
| --- | --- |
| `schemaVersion` | 必填，当前为整数 `1` |
| `main.memoryMiB` | 可选，主容器内存上限，整数 `64`–`16384`（默认 `512`） |
| `main.egress` | 可选，布尔值，是否放行公网出网（始终封禁私网与 `169.254.0.0/16`） |
| `main.volume.mountPath` | 可选，单私有 PVC `vol-<app-hash>` 挂载绝对路径（禁止系统目录） |
| `settings.<KEY>` | 可选，最多 64 个纯字符串运行参数（拦截平台保留键与 `LD_` 前缀），支持 `title`、`default`、`secret`、`required` |
| `sandboxes.maxConcurrent` | 可选，单应用并发沙盒 Pod 上限，整数 `1`–`64` |
| `sandboxes.templates.<name>` | 可选，最多 8 个同生共死沙盒模板（模板/容器/通道名须满足小写 RFC 1123 且最长 32 字符），含 `idleTimeoutSeconds`、`egress`、`egressPorts`（最多 32 个）、`containers`（最多 4 个，须 `65532:65532` 非 root、`tini` 作 1 号进程、镜像供 `crane` 锁定 `@sha256`）及 `channels`（最多 16 个） |

> 如需同步分发客户端包，将打包后的 `.skapp` 内容复制到镜像 `/opt/skynet/client/`（根目录直接包含 `manifest.json`），详见 [开发指南 · 接入新应用](../../docs/DEVELOPMENT.md#接入新应用)。

### 3. 推送镜像、提交审批与上线

```bash
make -C server/server_template images
docker buildx build --provenance=false --load -f <Dockerfile路径> -t 127.0.0.1:15000/<镜像名>:local .
docker push 127.0.0.1:15000/<镜像名>:local
./server/app_center/appctl submit --app-id <app_id> --name "<显示名称>" --image registry.skynet-registry.svc:15000/<镜像名>:local
```

1. App Center 通过 `crane` 锁定主镜像与沙盒镜像的不可变 `@sha256` 摘要并提取校验 `deploy.json` 与可选客户端包。
2. 管理员在「应用中心 → 服务管理」核对摘要、填齐必填参数并批准；首次批准自动开通专属库账号并持久化 `registration_key`。
3. 启动时在 `<project>-apps` 编排 ClusterIP Service、`Recreate` Deployment、单 PVC、不可变内容哈希 Secret（`app-<hash>-env-<hash10>`，`immutable: true`）与 NetworkPolicy；改参数自动切换新哈希 Secret 并清理旧 Secret。
4. 停用时排空缩容为 0（沙盒随应用 Pod 经 `ownerReferences` 自动由 K8s 回收），保留库、PVC 与参数；下架按 `skynet.io/app-hash` 单条删除全部 K8s 资源并撤销删库。

### 4. 日常运维与热修

```bash
./server/start.sh                                 # 构建并部署/滚动更新平台基础服务
./server/control.sh status                        # 查看节点状态
./server/control.sh stop                          # 优雅停服
./server/control.sh force-stop                    # 强制停止
./server/control.sh hotfix <node> <相对源码路径>... # 推送兼容缺陷热修
```

完整环境参数见 [配置说明](../../docs/CONFIGURATION.md) 与 [开发指南](../../docs/DEVELOPMENT.md)。

---

## 五、测试与高频排障

```bash
make -C server/server_template test             # 共享 C 运行时测试 + 模板离线 Busted 单测
make -C server/server_template test-integration # 6 项 Skynet 运行时集成冒烟
```

| 现象 / 报错 | 常见原因与处理 |
| --- | --- |
| `缺少子模块源码：server/server_template/3rd/...` | 仓库根目录执行 `git submodule update --init --recursive` |
| `模块名冲突 module=...` | 项目 `src` 与模板 `src` 存在同名 Lua 模块，重命名业务模块或直接复用模板模块 |
| `协议缺少应用前缀` / `协议缺少配对消息` | `.proto` 对外消息未以 `app_id` 的 PascalCase 开头或 `Req`/`Res` 未成对 |
| `stamp-version.sh` 失败 | `VERSION` 不是纯 `主.次.修订` 三段式数字 |
| `热更新不能新增/删除字段` / `不能修改数据字段` | 改动超出不停服热修范围，须重建镜像重启生效 |
| 启动报配置或数据库连接错误 | 核对 `etc/cfg/schema.lua` 校验规则与 Secret 注入环境变量 |
