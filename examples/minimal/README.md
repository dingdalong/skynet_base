# 最小三层起手骨架（`examples/minimal`）

本目录提供一套**零业务依赖、可直接运行与测试**的推荐三层目录骨架，方便新业务仓库（例如游戏服、独立后端平台）快速起步：

- **第 1 层 `server/skynet_base/`**：通过 Git Submodule 挂载的通用底座（不随业务修改分叉）；
- **第 2 层 `server/domain_sdk/`**：本业务体系的领域中间层（按领域重命名，例如 `game_sdk`），聚合多个节点共用的配置入口、协议或公共库；
- **第 3 层 `server/demo_node/`**：具体业务节点（按实际节点重命名，例如 `login`、`world`）。

---

## 一、开新仓 5 步上手

1. **创建新仓库**（保持默认 **SHA-1** 对象格式，切勿选用 SHA-256）：
   ```sh
   git init -b main my_project && cd my_project
   ```
2. **挂载 `skynet_base` 子模块并钉在稳定 tag**：
   ```sh
   git submodule add https://github.com/dingdalong/skynet_base.git server/skynet_base
   git -C server/skynet_base checkout <最新稳定 tag，如 v0.1.4>
   git submodule update --init --recursive
   ```
3. **复制起手骨架与编辑器规则到新仓根目录**：
   ```sh
   cp -R server/skynet_base/examples/minimal/server/* server/
   cp server/skynet_base/.editorconfig .editorconfig
   ```
4. **按业务重命名**：
   - 将 `server/domain_sdk/` 改名为你的领域层（如 `server/game_sdk/`），同步更新其中的 `etc/config.path`（`extra_layers`）、模块命名空间与节点里的 `include` / `Dockerfile` 路径；
   - 将 `server/demo_node/` 改名为你的第一个业务节点（如 `server/world/`）。
5. **构建底座镜像并跑通单测**：
   ```sh
   make -C server/skynet_base images
   make -C server/demo_node test
   ```

---

## 二、什么时候用两层，什么时候拆领域镜像 / 独立仓？

- **只需要纯两层（单节点小项目）**：删掉 `server/domain_sdk/`，把节点 `etc/config` 改为 `base_root = "../skynet_base/"` + `include "../../skynet_base/etc/config.path"`，节点 `etc/cfg/init.lua` 改为 `return require("config.loader").load(require("etc.cfg.schema"))`，再删去 `Dockerfile` 里复制 `domain_sdk` 的两行即可。
- **节点超过 2 个或领域层包含原生 C 扩展**：可给领域层新增独立 `Dockerfile`（基于 `skynet-base-runtime:local` / `skynet-base-dev:local`），各业务节点再基于领域镜像构建，减少重复复制与编译。
- **领域层何时拆成独立仓库**：在第一个项目迭代期留在业务仓内即可（单仓一次提交联调）；等出现**第二个同类项目**需要长期同步复用该领域层时，再按 `skynet_base` 同样方式抽成独立仓。

更多底座规范与协作纪律见 [底座使用指南](../../README.md) 与 [开发模式手册](../../docs/patterns.md)。
