# `skynet_base` 仓库开发规范

> **作用域声明**：本文件仅在**直接以 `skynet_base` 为工作区根目录独立开发底座**时适用；若本仓库作为子模块挂载于业务仓库（如 `server/skynet_base/`），请以宿主仓根目录 `AGENTS.md` 为准。

本仓库提供跨项目复用的 Skynet + Lua 5.5 通用服务端运行底座与工具链。使用与接入导航见 [README.md](README.md)，按主题检索手册见 [skynet-base Skill](.agents/skills/skynet-base/SKILL.md)，纯运行时踩坑经验见 [LESSONS.md](LESSONS.md)（`SB-*`）。

## 核心红线

- **底座纯净度与独立性**：严禁引入任何业务领域语义、专有协议、单产品部署约定或指向仓外路径的相对链接；`skynet_base` 必须始终能以自身目录为 Docker 构建上下文独立构建与测试。
- **路径与配置边界**：唯一路径真源为 [etc/config.path](etc/config.path)（区分 `include` 相对配置文件目录与变量相对运行时工作目录）；`src/` 中仅 [config/loader.lua](src/lualib/config/loader.lua) 允许直接调用 `os.getenv` / `skynet.getenv`（派生项目限 `etc/cfg/` 与配置加载层）；`cluster.auth` 必填且无默认值。
- **通信、管道与随机安全**：节点内统一用 `rpc`，跨节点统一用 `network.rpc`，协程让出防重入用 `skynet.queue` + `<close>` 守卫；严禁在 Skynet 服务或测试工具中对子进程管道调用 `socket.bind`（见 [SB-004](LESSONS.md#sb-004)）；严禁使用弱随机 `randomkey`（二进制随机字节用 `helper.crypto.random_bytes`，文本令牌用 `helper.crypto.random_hex`）。
- **类设计、注释与热更新**：有状态对象统一用 `class()` 并在 `ctor` 显式声明全部字段（未初始化写 `nil`）与 Sumneko 类型注释；热更新严格遵守 [热更新编码规范](docs/patterns.md#五热更新编码规范)。
- **单主干协作与经验沉淀**：严禁为单个业务仓开设定制分支，遵循 [跨项目 Submodule 协作与防分叉纪律](README.md#六跨项目-submodule-协作与防分叉纪律)（切 `main` → 本地联调 → 推 `main` 验 CI → 绿提交打 tag → 业务仓切 tag）；新增/修改模块同步更新 `docs/*.md` 与导航，纯 Skynet / Lua / 通用网络暗坑按 `SB-NNN` 记入 [LESSONS.md](LESSONS.md) 并递增顶部「下一编号」。

## 验证门禁

- 代码或构建脚本改动交付前必须通过底座完整门禁：`make check`（包含纯净度与文档自检、镜像构建、单测、9 项集成冒烟、最小骨架验证、格式与隐式全局变量检查）。
- 仅改文档、规范或 Skill 时，至少确认链接、格式与自检脚本通过：`make check-sdk`（需先初始化 `3rd/` 子模块）。
