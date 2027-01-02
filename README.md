# Skynet 通用服务端底座（`skynet_base`）

`skynet_base` 是可跨项目复用的通用 Skynet + Lua 5.5 服务端运行底座与开发框架，可通过 Git Submodule 挂载到各业务仓库的 `server/skynet_base/` 目录。

它提供开箱即用的基础能力：Skynet 运行时、Lua 5.5 标准库扩展、类与热修内核、节点启动与逆序单阶段关服、节点内超时 RPC、集群大小包保序与可选白名单鉴权、配置合并校验器、MongoDB 基类、共享 Protobuf 与加密扩展、格式化工具链与测试脚手架。

> - 独立开发红线与验证门禁见 [AGENTS.md](AGENTS.md)，面向 AI 编程 Agent 的检索导航、归属决策与自检入口见 [.agents/skills/skynet-base/SKILL.md](.agents/skills/skynet-base/SKILL.md)。
> - 纯 Skynet / Lua 运行时与通用 K8s 网络踩坑记录见 [LESSONS.md](LESSONS.md)（`SB-*`）。

---

## 一、专题手册导航（去哪查、怎么查）

详细的模块入口、推荐开发模式与避坑边界按主题拆在 `docs/` 下（不重复抄写源码明细，命中模块后直接读对应源码）：

| 主题手册 | 你要做什么时看它 |
| --- | --- |
| [开发模式、目录归纳与热修规范](docs/patterns.md) | 查运行目录与多层路径、决定代码放业务仓还是进底座、扩展 `preload/luaext`、选 `class()` 还是纯模块、写 Sumneko 注释、遵循热更新编码规范 |
| [服务生命周期与节点内 RPC](docs/service-and-rpc.md) | 启动节点（含多实例 `index` 注入）、写标准 Skynet 服务、使用 `base_error`、发起节点内 `rpc.call*` 与防协程重入 |
| [内部 HTTP 服务、指标采集与日志分级](docs/http-and-metrics.md) | 搭建轻量内部 HTTP 运维端点（`http_router`/`http_server`）、采集/合并/渲染 Prometheus 指标（`helper.metrics`、`Node:metrics`）、动态切换全节点日志级别，以及容器 `/metrics`、标签与 stdout 日志暴露契约 |
| [配置加载、MongoDB 与 Redis 访问](docs/config-and-database.md) | 接入 `config.loader` 配置与 `secret_file`/`runtime.log_level` 校验、通过 `.database` 读写/建索引，或通过 `.redis` 与 `helper.redis_lock` 使用 Redis 缓存与分布式锁 |
| [集群通信与网络层](docs/network.md) | 配置必填 `cluster.auth`（`"none"` 或 `"allowlist"`）、统一本地/跨节点 `network.rpc`（含 `select_call` 与非让出 `send`）、大小包保序与断连重连 |
| [通用工具库、原生 C 扩展与测试脚手架](docs/helpers-native-and-testing.md) | 查 `helper/*`（加密/HMAC/哈希/异步 DNS/定时器/按键队列/令牌桶/事件总线/Protobuf/服务池/版本号）、`skynet_crypto` C 模块、构建校验脚本、`testkit/*` 与 `project.mk` |
| [现场排障手册（观测指标与控制台联动）](docs/diagnostics.md) | 按「卡了 / 慢了 / 内存涨了 / 磁盘满了」结合外部观测、`skynet-console` 命令与 `docker system df` 快速定位问题 |
| [最小三层起手骨架](examples/minimal/README.md) | 新建业务仓库（如游戏服/独立平台）时直接复制起步，含第 2 层领域中间层与第 3 层节点完整示例 |

---

## 二、底座镜像分层与独立构建命令

底座通过多阶段 [Dockerfile](Dockerfile)（以本目录自身为构建上下文，零外部依赖）产出 4 个标准镜像目标：

```mermaid
flowchart LR
    SRC["skynet_base 源码与 3rd 子模块"] --> BUILD["build 镜像 (编译期)"]
    BUILD --> RUNTIME["runtime 镜像 (独立节点底座)"]
    BUILD --> DEV["dev 镜像 (单测与集成测试)"]
    BUILD --> FMT["formatter 镜像 (LuaLS / clang-format)"]
    RUNTIME --> LAYER["可选上层扩展镜像 / 业务节点镜像"]
```

| 镜像目标 | 镜像名模板 | 用途 |
| --- | --- | --- |
| `build` | `[<仓库>/]skynet-base-build:<tag>` | 编译 Skynet、Lua 5.5、luaposix 与 `skynet_crypto.so`；派生项目编译自有 `.so` 时的编译基镜像 |
| `runtime` | `[<仓库>/]skynet-base-runtime:<tag>` | 独立节点（或上层领域环境/SDK 镜像）的运行底座 |
| `dev` | `[<仓库>/]skynet-base-dev:<tag>` | 携带 Busted、`jq`、`openssl`、`python3` 等开发测试依赖，用于底座与各派生项目的离线单测、集成测试与容器开发终端 |
| `formatter` | `[<仓库>/]skynet-base-formatter:<tag>` | 统一提供 LuaLS 与 `clang-format` 格式化检查 |

```bash
make images           # 准备 build / runtime 预制环境镜像（本地统一 :local + LABEL 指纹复用，覆盖自动回收旧悬空 ID）
make dev-image        # 准备开发测试环境镜像
make formatter-image  # 准备代码格式化镜像
make export-env       # 将 4 个环境镜像去重打包为离线归档（ENV_ARCHIVE / EXPORT_PLATFORM 可选）
make import-env       # 在无网内网导入离线环境归档
make dev-shell        # 以离线 dev 容器打开交互式开发终端（--network none）
```

预制镜像解析与离线切换统一由 [deploy/env-images.sh](deploy/env-images.sh) 驱动，支持以下环境变量：

| 变量 | 可用值 | 说明 |
| --- | --- | --- |
| `BASE_IMAGE_MODE` | `auto`（默认）、`local`、`pull`、`prebuilt` | `auto` 优先按 `LABEL skynet.base.fingerprint` 毫秒级复用本机镜像（本地不配仓时统一固定 `:local`，变更即原地覆盖并由 `docker-build.sh` 自动回收旧悬空 ID；配远程仓且处于干净 tag 时按 tag 拉取） |
| `BASE_IMAGE_REGISTRY` | 空（默认）或仓库前缀（如 `harbor.internal/skynet`） | 为空时本地固定使用 `:local` 标签复用；配置后在干净 tag 下采用版本标签并支持从指定私仓或远程仓拉取 |
| `BASE_IMAGE_TAG` | 空（本地默认 `local`，配仓时自动取干净 Git tag）或指定版本 | 显式覆盖底座镜像版本标签 |
| `BASE_IMAGE_PULL_ALWAYS` | `0`（默认）、`1` | `BASE_IMAGE_MODE=pull` 时即使本机已存在镜像也强制重新 `docker pull` |
| `OFFLINE` | `0`（默认）、`1` | 开启后要求走预制镜像并严格核验 `LABEL` 指纹（未指定 `BASE_IMAGE_MODE` 或为 `auto` 时切为 `prebuilt`，若显式指定 `local`/`pull` 则报错退出）、关闭构建代理并在未指定 `BUILD_NETWORK` 时追加 `--network=none` |
| `BUILD_PROXY` | `auto`（默认）、`off`、`system`、`<URL>` | `deploy/docker-build.sh` 构建代理模式，可配合 `BUILD_EXTRA_NO_PROXY` 追加免代理地址；`--load -t` 覆盖同名标签成功后自动回收已无标签引用的旧镜像 ID |
| `BUILD_NETWORK` | 空（默认）、`none` | 强制给 `docker buildx build` 传入 `--network=<值>`，兜底业务镜像零联网构建 |
| `BUILD_PLATFORM` | 空（默认本机架构）或目标架构（如 `linux/amd64`） | 显式指定镜像构建、拉取与检视的目标平台 |
| `EXPORT_PLATFORM` | 空（默认本机架构）或目标架构（如 `linux/amd64`） | `export-env` 按目标架构导出离线归档并记录在 `.manifest.txt` 中 |
| `ENV_ARCHIVE` / `ENV_BASE_TARGETS` | 归档路径 / 空格分隔目标（默认 `build runtime dev formatter`） | 自定义 `export-env` / `import-env` 归档路径与导出目标集合 |
| `DEBIAN_IMAGE` / `LUAROCKS_URL` / `LUALS_RELEASE_BASE_URL` | 私有基础镜像与源码/二进制下载前缀 | 纯内网或弱网编译底座镜像时，覆写默认 Debian 基础镜像、LuaRocks 与 LuaLS 下载源 |

---

## 三、快速接入独立节点

> 推荐直接参考或复制内置的[最小三层起手骨架](examples/minimal/README.md)（含第 2 层领域中间层 `domain_sdk`、第 3 层节点 `demo_node`、单测与 `Dockerfile`，并随底座 CI 实跑验证）。

以把本仓库挂载到业务仓 `server/skynet_base/` 为例：

1. 在节点 `etc/config` 写入（注意 `include` 相对当前配置文件目录，`base_root` 相对运行时工作目录 `/opt/skynet/server/<节点>`）：
   ```lua
   base_root = "../skynet_base/"
   thread = 4
   include "../../skynet_base/etc/config.path"
   ```
   如需在节点与底座之间插入中间定制层，额外设置 `extra_layers = "../my_sdk/"`（可分号分隔多层）与可选非层路径 `extra_lua_path`，底座会自动按顺序生成 `luaservice`、`lua_path`、`lua_cpath` 并导出 `layer_roots`。
2. 在 `etc/cfg/` 基于 `config.loader` 组合默认配置并显式声明 `cluster.auth`（内网互信节点写 `"none"`，跨信任域节点写 `"allowlist"` 并配置 `exposed`），详见 [配置与数据库手册](docs/config-and-database.md) 与 [集群通信与网络层](docs/network.md)。
3. 在 `src/main.lua` 调用 `require("node").init(function(node) ... end)` 拉起业务服务。
4. `Dockerfile` 以 `FROM skynet-base-runtime:local` 为基础，构建期运行 `check_modules.lua` 与 `stamp-version.sh`；测试 `makefile` 引入 `include ../skynet_base/project.mk`。

---

## 四、构建期校验与运维脚本

| 脚本 | 作用 |
| --- | --- |
| `deploy/env-images.sh` | 解析底座预制环境镜像（`auto`/`local`/`pull`/`prebuilt`）、本地 `:local` + `LABEL` 指纹复用与远程 tag 拉取，以及离线导出/导入 |
| `deploy/docker-build.sh` | 统一封装 `docker buildx build`（代理、`OFFLINE=1`、`--network`、`--platform`），并在 `--load -t` 覆盖成功后自动回收悬空旧镜像 ID |
| `deploy/check-submodules.sh` | 校验 `3rd/*` 子模块源码齐全 |
| `../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua` | 校验业务层、中间层与底座之间无同名 Lua 模块冲突 |
| `../skynet_base/bin/lua ../skynet_base/deploy/healthcheck.lua <port> [path] [timeout_sec]` | 无 `curl` 运行镜像内通过 `luaposix` 探活本机 `/healthz`（默认超时 3 秒，供 compose healthcheck 使用） |
| `sh ../skynet_base/deploy/stamp-version.sh VERSION` | 校验 `VERSION` 为 `X.Y.Z` 并追加镜像内容 12 位摘要 |
| `deploy/entrypoint.sh` | `runtime` 镜像默认入口脚本，将容器 `SIGTERM`/`SIGINT` 翻译为 `<control_dir>/skynet-stop` 优雅关服请求（不强杀） |
| `deploy/console.sh <status|stop> [port]` | `3rd/skynet-console` 客户端薄封装，查询节点状态或触发关服 |
| `3rd/skynet-console/bin/skynet-console [-p 端口] [-w 秒] [-t 超时秒] [命令]` | 连接本地 `skynet_console` 执行 `list`/`top`/`task`/`diagnose` 等现场诊断命令或进入 REPL |
| `tools/format_sources.lua` / `tools/check_format.sh` / `tools/check_globals.lua` | 支持 `--root <dir>` 对指定仓库根目录格式化、检查换行/尾空白，并用 Lua 5.5 `global <const> *` 静态拦截隐式写全局 |

---

## 五、自检、测试与高频排障

```bash
make check                                                         # 底座完整门禁（纯净度、镜像、单测、集成冒烟、起手骨架、格式与隐式全局变量检查，与 CI 一致）
make test                                                          # 底座离线 Busted 单元测试
make test-integration                                              # 底座 9 项 Skynet 真实进程集成冒烟
make test-example                                                  # 验证最小三层起手骨架（运行冒烟与示例镜像构建）
make check-format                                                  # 检查底座格式与换行规范
make check-globals                                                 # 使用 Lua 5.5 静态拦截隐式全局变量
make check-sdk                                                     # 底座文档覆盖、SB-* 经验与纯净度门禁
```

| 现象 / 报错 | 常见原因与处理 |
| --- | --- |
| `缺少子模块源码：3rd/...` | 在仓库根目录执行 `git submodule update --init --recursive` |
| `模块名冲突 module=...` | 项目 `src` 与底座（或中间层）存在同名 Lua 模块，重命名业务模块或直接复用底座模块 |
| `服务器配置 cluster.auth 必须是 none 或 allowlist` | `cluster.auth` 为必填项，显式配置 `"none"` 或 `"allowlist"` |
| `cluster.auth 为 none 时禁止配置 cluster.exposed` | 免鉴权模式不读取白名单，删除 `cluster.exposed` 或改用 `"allowlist"` |
| `stamp-version.sh` 失败 | `VERSION` 不是纯 `主.次.修订` 三段式数字 |
| `热更新不能新增/删除字段` / `不能修改数据字段` | 改动超出不停服热修范围，须重建镜像重启生效 |

---

## 六、跨项目 Submodule 协作与防分叉纪律

多个业务仓共用 `skynet_base` 时，统一遵循以下纪律，避免底座分叉、悬空提交与误发坏 tag：

1. **单一主干 + 业务仓钉 tag + 统一 SHA-1**：
   - `skynet_base` 只维护一条经独立 Docker CI（`Skynet Base CI`）保护的 `main` 分支，**严禁为单个业务仓开设长期定制分支**；
   - 业务仓与底座仓均保持默认 **SHA-1** 对象格式（切勿选用 SHA-256，否则无法挂载 SHA-1 子模块）；
   - 业务仓默认钉在稳定 tag（如 `v0.1.0`），按需升级。
2. **平台无关的相对路径子模块 + 防悬空检查**：
   - 同组织/同群组内的自有子模块（例如 `3rd/skynet-console` 以及下游仓挂载的 `skynet_base`）在 `.gitmodules` 中统一使用相对路径（`../<repo>.git`），在 GitHub、私有 GitLab、Gitea 与本地裸仓中都会自动继承父仓域名、组织/群组与协议（SSH 或 HTTPS），不绑定单一 Git 托管平台；
   - 外部开源第三方依赖（如 `cloudwu/skynet` 等）如需纯内网离线克隆，可在私有 Git 平台建镜像并通过 `git config url."<内网镜像前缀>".insteadOf "https://github.com/"` 改写，或直接通过 `BASE_IMAGE_REGISTRY` / `make export-env` 分发预制镜像跳过源码构建；
   - 开发者本机建议开启未推送子模块拦截检查：
     ```bash
     git config --global push.recurseSubmodules check
     ```
3. **跨仓联调四步节奏（防 detached HEAD 与坏 tag）**：
   1. **本地联调**：在业务仓内就地改底座前，先执行 `git -C server/skynet_base switch main` 脱离 detached HEAD，改完在底座和业务仓跑完本地验证；
   2. **先推 `main` 验 CI**：提交并推送 `skynet_base` 的 `main`，等待 CI 门禁（如 `.github/workflows/ci.yml` 或私有 GitLab CI / Gitea Actions 的 `make BASE_IMAGE_MODE=local check`）变绿；
   3. **在绿色提交上打 tag**：确认 CI 通过后再打新 tag（如 `v0.1.1`）并推送 tag；
   4. **业务仓切回新 tag**：执行 `git -C server/skynet_base checkout v0.1.1`，再提交并推送业务仓。
4. **双向回流与职责边界**：
   - 纯 Lua / Skynet / K8s 网络与运行时通用能力及踩坑（`SB-*`）回流 `skynet_base`；
   - 特定业务协议、平台控制面与单产品部署约定留在对应业务仓或业务中间层；
   - 运维/热修等脚本待至少两个真实业务仓出现共同需求后再按真实场景抽回 `skynet_base`。
