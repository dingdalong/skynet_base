---
name: skynet-base
description: 在开发、维护或接入基于 skynet_base 的 Skynet 服务端节点（或扩展 skynet_base 底座自身）时使用，用于检索底座能力、判断新代码放业务仓还是进底座、遵循 Skynet 编码与热修红线，以及执行底座纯净度与文档门禁。
metadata:
  short-description: 引导复用与维护通用 skynet_base 底座
---

# `skynet_base` 开发与复用引导

本 Skill 只做按需导航、归属决策与底座自检流程，不抄写源码明细。独立开发红线见 [AGENTS.md](../../../AGENTS.md)，人类上手与部署入口在 [README.md](../../../README.md)，各主题能力地图与避坑边界统一维护在 `docs/`，纯运行时踩坑记在 [LESSONS.md](../../../LESSONS.md)（`SB-*`）。

## 1. 先按需查能力，再动手写代码

写新模块或公共函数前，按你当前要做的事情，**只打开下面对应的 1 份主题手册**确认底座是否已有现成能力；命中模块后再直接读其源码：

| 你要做什么 | 先读这份手册 |
| --- | --- |
| 运行入口、多层路径、决定代码放哪、扩展 `preload/luaext`、选 `class()`/继承、写 Sumneko 注释、热更新编码规范 | [patterns.md](../../../docs/patterns.md) |
| 启动节点（含多实例 `index`）、写 Skynet 服务、用 `base_error`、节点内 `rpc.call*` 与防协程重入 | [service-and-rpc.md](../../../docs/service-and-rpc.md) |
| 内部 HTTP 路由/服务端（`http_router`/`http_server`）、Prometheus 指标（`helper.metrics`、`Node:metrics`）、日志分级广播，以及容器 `/metrics`、标签与 stdout 日志暴露契约 | [http-and-metrics.md](../../../docs/http-and-metrics.md) |
| 接入 `config.loader`（含 `secret_file`/`runtime.log_level`）、通过 `.database` 读写/建索引，或通过 `.redis` 与 `helper.redis_lock` 使用 Redis 缓存与 `<close>` 分布式锁 | [config-and-database.md](../../../docs/config-and-database.md) |
| 配置必填 `cluster.auth`（`"none"` / `"allowlist"`）、统一本地/跨节点 `network.rpc`（`send`/`select_call`）、保序与断连重连 | [network.md](../../../docs/network.md) |
| `helper/*`（加密/HMAC/哈希/异步 DNS/定时器/按键队列/令牌桶/事件总线/Protobuf/服务池/版本号）、`skynet_crypto` C 模块、`testkit/*` 与 `project.mk` | [helpers-native-and-testing.md](../../../docs/helpers-native-and-testing.md) |
| 现场排障（卡/慢/内存/磁盘）的 `skynet-console` 命令、外部观测排查思路与宿主机资源核查 | [diagnostics.md](../../../docs/diagnostics.md) |
| 底座预制环境镜像、离线导出/导入、独立接入、构建期校验、排障与 Submodule 防分叉纪律 | [README.md](../../../README.md) |
| 新建业务仓库、搭建三层领域中间层（`*_sdk`）或两层节点起手骨架 | [examples/minimal/README.md](../../../examples/minimal/README.md) |

## 2. 放业务仓、增强旧模块、还是进 `skynet_base`？

1. **底座已有现成或同类能力**：直接复用；若只差小参数/小行为且不引入任何单业务假设，**优先兼容增强底座模块并补单测**，不要在业务仓另写一套。
2. **纯 Lua 标准库缺口**（极稳定、零业务语义，如 `table.*` / `string.*`）：放入 `src/lualib/luaext/<stdlib>.lua` 并在 `preload.lua` 预加载（接受不可热修代价）。
3. **跨多个独立项目通用的 Skynet 基础设施**（配置校验器、集群保序、加密、Protobuf、测试脚手架等）：放入 `src/lualib/` 对应子目录。
4. **任何夹带特定业务领域、平台协议或单一产品部署约定的代码**（包括领域框架或行业模板）：严禁放入 `skynet_base`，必须留在对应业务仓的领域中间层（`*_sdk`）或业务节点中；仅待出现第二个同类项目需长期同步复用时，再将该领域层抽为独立仓。

## 3. 核心红线（写代码和审查必核）

- **路径与配置**：唯一路径真源 `etc/config.path`（区分 `include` 相对配置文件目录与变量相对运行时工作目录）；`os.getenv` / `skynet.getenv` 只准进 `etc/cfg/` 与 `config.loader`（上层业务框架可进一步收紧至仅走 `config.loader` 白名单）；`cluster.auth` 必填无默认值。
- **类与注释**：有状态对象用 `class()` 并在 `ctor` 声明全部字段（未初始化写 `nil`），顶部补完整 `---@class` / `---@field` / `---@param` / `---@return`。
- **通信、管道、随机与信号**：节点内统一 `rpc.call*`/`rpc.send`；协程让出防重入用 `skynet.queue` + `<close>` 守卫；严禁在 Skynet 内对子进程管道调用 `skynet.socket.bind`（[SB-004](../../../LESSONS.md#sb-004)）；严禁使用弱随机 `randomkey`（二进制随机字节改用 `helper.crypto.random_bytes`，文本令牌改用 `helper.crypto.random_hex`）；注册进程级信号须保留 Skynet 既有处理（如 `SIGHUP`）。
- **热更新**：仅用于兼容缺陷修复，长期对象须方法与数据分离、不得缓存方法函数（详见 [热更新编码规范](../../../docs/patterns.md#五热更新编码规范)）。
- **预制环境与零联网构建**：跨项目通用的编译与运行工具链沉淀在底座 `Dockerfile`（经 [deploy/env-images.sh](../../../deploy/env-images.sh) 在本地统一 `:local` + `LABEL` 指纹复用、配远程仓时按 tag 复用，并支持 `export-env` / `import-env` / `OFFLINE=1`，由 `deploy/docker-build.sh` 覆盖自动回收旧悬空 ID）；项目专属外网下载（`apt-get` / `curl` / `npm` 等）须沉入各业务仓的领域环境层，业务节点镜像构建统一强制 `--network=none`。
- **底座纯净度**：`skynet_base` 必须能以自身目录为 Docker 构建上下文独立构建与测试，零外链指向外部仓库。

## 4. 改动底座后的同步与验收义务

改动或扩展 `skynet_base` 本身时：

1. 补齐对应 Busted 单测（必要时补 Skynet 进程集成冒烟）；
2. **同步更新对应 `docs/*.md`**（增删主题文档时同步更新 `README.md` 与本 `SKILL.md` 的导航表）；
3. 若沉淀纯 Skynet / Lua 运行时踩坑，按 `SB-NNN` 记入 [LESSONS.md](../../../LESSONS.md) 并递增顶部「下一编号」；
4. 运行以下底座完整门禁直到通过：

```bash
make check
```

## 5. Submodule 跨项目协作纪律

在业务仓内修改 `server/skynet_base/` 时，必须遵循 [跨项目 Submodule 协作与防分叉纪律](../../../README.md#六跨项目-submodule-协作与防分叉纪律)：

- 严禁为单个业务项目在 `skynet_base` 开设定制分支；业务仓与底座仓均保持默认 **SHA-1** 对象格式。
- 就地修改底座前先 `git switch main` 避开 detached HEAD；遵循「本地联调验证 → 推送 `skynet_base` `main` 确认 CI 绿 → 打新 tag → 业务仓切到该 tag」顺序。
