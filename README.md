# Skynet 通用服务端底座（`skynet-base`）

`skynet-base` 是可跨项目复用的通用 Skynet + Lua 5.5 服务端运行底座与开发框架，可通过 Git Submodule 挂载到各业务仓库的 `server/skynet_base/` 目录。

它提供开箱即用的基础能力：Skynet 运行时、Lua 5.5 标准库扩展、类与热修内核、节点启动与逆序单阶段关服、节点内超时 RPC、集群大小包保序与可选白名单鉴权、配置合并校验器、MongoDB 基类、共享 Protobuf 与加密扩展、格式化工具链与测试脚手架。

> - 面向 AI 编程 Agent 的检索导航、归属决策与自检入口见 [.agents/skills/skynet-base/SKILL.md](.agents/skills/skynet-base/SKILL.md)。
> - 纯 Skynet / Lua 运行时与通用 K8s 网络踩坑记录见 [LESSONS.md](LESSONS.md)（`SB-*`）。

---

## 一、专题手册导航（去哪查、怎么查）

详细的模块入口、推荐开发模式与避坑边界按主题拆在 `docs/` 下（不重复抄写源码明细，命中模块后直接读对应源码）：

| 主题手册 | 你要做什么时看它 |
| --- | --- |
| [开发模式、目录归纳与热修规范](docs/patterns.md) | 查运行目录与多层路径、决定代码放业务仓还是进底座、扩展 `preload/luaext`、选 `class()` 还是纯模块、写 Sumneko 注释、遵循热更新编码规范 |
| [服务生命周期与节点内 RPC](docs/service-and-rpc.md) | 启动节点、写标准 Skynet 服务、使用 `base_error`、发起节点内 `rpc.call*` 与防协程重入 |
| [配置加载与 MongoDB 访问](docs/config-and-database.md) | 接入 `config.loader` 配置与环境变量校验、通过 `.database` 读写 MongoDB 或继承 `database.base` 建索引 |
| [集群通信与网络层](docs/network.md) | 配置必填 `cluster.auth`（`"none"` 或 `"allowlist"`）、跨节点大小包保序、断连重连与 K8s 网络保护 |
| [通用工具库、原生 C 扩展与测试脚手架](docs/helpers-native-and-testing.md) | 查 `helper/*`（加密/哈希/Protobuf/服务池/版本号）、`skynet_crypto` C 模块、构建校验脚本、`testkit/*` 与 `project.mk` |

---

## 二、底座镜像分层与独立构建命令

底座通过多阶段 [Dockerfile](Dockerfile)（以本目录自身为构建上下文，零外部依赖）产出 4 个标准镜像目标：

```mermaid
flowchart LR
    SRC["skynet-base 源码与 3rd 子模块"] --> BUILD["build 镜像 (编译期)"]
    BUILD --> RUNTIME["runtime 镜像 (独立节点底座)"]
    BUILD --> DEV["dev 镜像 (单测与集成测试)"]
    BUILD --> FMT["formatter 镜像 (LuaLS / clang-format)"]
    RUNTIME --> LAYER["可选上层扩展镜像 / 业务节点镜像"]
```

| 镜像目标 | 本地镜像名 | 用途 |
| --- | --- | --- |
| `build` | `skynet-base-build:local` | 编译 Skynet、Lua 5.5、luaposix 与 `skynet_crypto.so`；派生项目编译自有 `.so` 时的编译基镜像 |
| `runtime` | `skynet-base-runtime:local` | 独立节点（或上层定制 SDK 镜像）的运行底座 |
| `dev` | `skynet-base-dev:local` | 携带 Busted 等测试依赖，用于底座与各派生项目的离线单元测试与集成测试 |
| `formatter` | `skynet-base-formatter:local` | 统一提供 LuaLS 与 `clang-format` 格式化检查 |

```bash
make images           # 构建 build / runtime 基础镜像
make dev-image        # 构建开发测试镜像
make formatter-image  # 构建格式化镜像
```

> `deploy/docker-build.sh` 支持通过 `BUILD_PROXY`（默认 `auto`，支持 `off` / `system` / `<URL>`）按需透传构建代理，并支持上层通过 `BUILD_EXTRA_NO_PROXY` 追加私仓等免代理地址。

---

## 三、快速接入独立节点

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
| `deploy/check-submodules.sh` | 校验 `3rd/*` 子模块源码齐全 |
| `../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua` | 校验业务层、中间层与底座之间无同名 Lua 模块冲突 |
| `sh ../skynet_base/deploy/stamp-version.sh VERSION` | 校验 `VERSION` 为 `X.Y.Z` 并追加镜像内容 12 位摘要 |
| `deploy/console.sh <status|shutdown> [port]` | 连接本地 `debug_console` 查询节点状态或触发关服 |
| `tools/format_sources.lua` / `tools/check_format.sh` | 支持 `--root <dir>` 对指定仓库根目录格式化与检查换行/尾空白 |

---

## 五、自检、测试与高频排障

```bash
make test                                                          # 底座离线 Busted 单元测试
make test-integration                                              # 底座 5 项 Skynet 真实进程集成冒烟
make check-format                                                  # 检查底座格式与换行规范
python3 .agents/skills/skynet-base/scripts/check_base_sdk.py       # 底座文档覆盖、SB-* 经验与纯净度门禁
```

| 现象 / 报错 | 常见原因与处理 |
| --- | --- |
| `缺少子模块源码：3rd/...` | 在仓库根目录执行 `git submodule update --init --recursive` |
| `模块名冲突 module=...` | 项目 `src` 与底座（或中间层）存在同名 Lua 模块，重命名业务模块或直接复用底座模块 |
| `缺少有效的服务器配置 cluster.auth` | `cluster.auth` 为必填项，显式配置 `"none"` 或 `"allowlist"` |
| `cluster.auth 为 none 时禁止配置 cluster.exposed` | 免鉴权模式不读取白名单，删除 `cluster.exposed` 或改用 `"allowlist"` |
| `stamp-version.sh` 失败 | `VERSION` 不是纯 `主.次.修订` 三段式数字 |
| `热更新不能新增/删除字段` / `不能修改数据字段` | 改动超出不停服热修范围，须重建镜像重启生效 |
