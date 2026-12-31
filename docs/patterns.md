# 开发模式、目录归纳与热修规范

本手册回答写服务端 Lua 代码时最常遇到的设计问题：**运行入口与分层路径、代码放哪、用 `class` 还是纯模块、怎么写注释、怎么写可热修代码**。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 浅拷贝 / 深拷贝 table（已全局预加载） | `table.copy`、`table.deep_copy` | [preload.lua](../src/lualib/base/preload.lua) · [table.lua](../src/lualib/luaext/table.lua) |
| 定义有状态类与构造器 | `require("class")()`、`Class:new(...)` | [class.lua](../src/lualib/base/class.lua) |
| 模块热修校验与原位替换 | `require("hotfix")` | [hotfix.lua](../src/lualib/base/hotfix.lua) |
| 节点多层热修文件映射与广播 | `require("helper.hotfix_watch")` | [hotfix_watch.lua](../src/lualib/helper/hotfix_watch.lua) |

---

## 一、目录归纳与统一分层路径

### 运行目录与路径基准（两种相对规则严禁混淆）

- 节点统一从 Linux 镜像的 `/opt/skynet/server/<项目>` 启动，底座位于 `../skynet_base`，启动命令为 `../skynet_base/3rd/skynet/skynet etc/config`。
- **`include` 路径**：相对**写该行的配置文件所在目录**解析（例如节点 `etc/config` 写 `include "../../skynet_base/etc/config.path"`）。
- **配置变量值**（`base_root`、`extra_layers`）：运行时相对**进程工作目录** `/opt/skynet/server/<项目>` 解析（例如 `base_root = "../skynet_base/"`）。
- **统一多层布局**：每层均遵循 `src/`、`src/lualib/`、`src/service/`、`luaclib/` 目录布局；[config.path](../etc/config.path) 接收有序层列表 `extra_layers` 并导出 `layer_roots` 供 `HotfixWatch` 与独立脚本（经 `dofile` 调用 [export_path.lua](../etc/export_path.lua)）共用。
- **短名拍平规则**：仅规范化后与 `base_root` 相等的那一层拍平 `src/lualib/base/` 短名；构建期由 [check_modules.lua](../deploy/check_modules.lua) 拦截跨层同名模块冲突。
- 发布号维护在项目根目录 `VERSION`（由 `helper.node_version.read()` 读取）。

### `skynet_base` 内部目录

- `src/lualib/luaext/`：Lua 官方标准库增强，由 `preload.lua` 在每个服务 VM 启动前预加载（Busted 单测同样经 `--helper` 加载）。**只放极稳定、高频、零业务语义的纯函数**。
- `src/lualib/base/`：框架核心（在 `etc/config.path` 中拍平，业务代码用短名 `require("class")` / `require("rpc")` / `require("log")` / `require("base_error")`）。
- `src/lualib/helper/`：跨项目复用的独立纯工具模块（按需 `require("helper.xxx")`，支持热修）。
- `src/lualib/config/`、`network/`：通用配置校验器与跨节点 Cluster 封装。
- `src/service/`：统一服务启动壳、MongoDB 基类与 Redis 基类。
- `native/`：纯通用 C 扩展（如 `skynet_crypto`）；**任何单业务项目专属 C 模块严禁放进底座**。

### 派生业务项目 / 中间层

> 完整可运行的三层目录与接入示例见[最小三层起手骨架](../examples/minimal/README.md)。

- **三层演进原则**：推荐采用「`skynet_base`（通用底座）→ 领域中间层 `*_sdk` → 具体业务节点」三层结构。领域中间层在首个业务项目演进期直接留在业务仓内；待出现第二个同类业务仓需要长期同步复用时，再抽成独立仓库，严禁将专业领域框架塞入 `skynet_base`。
- `src/lualib/`：本项目（或该中间层）内多个服务共用的库。
- `src/service/<name>/init.lua`：服务入口；同目录其余 `.lua` 放仅该服务私有的子模块（如 `handler.lua`）。
- `etc/cfg/`：唯一允许读取 `os.getenv` / `skynet.getenv` 的配置目录。
- `native/`：仅本项目使用的 C 模块，在项目 `Dockerfile` 中编译到 `./luaclib/`。

---

## 二、放本地、增强旧模块、还是进底座？

1. **先查再写**：写通用工具前，先扫 `docs/` 目录确认是否已有现成能力；已有则直接复用。
2. **同类能力优先增强**：职责一致且不夹带单业务假设时，优先兼容增强现有模块并补单测，不平行造第二套；若旧实现明显不适配，先规划小重构替换全部调用方并删除旧代码。
3. **分层归属原则**：
   - 纯 Lua 标准库缺口 → 进 `luaext/` + `preload.lua`（接受不可热修代价）；
   - 跨独立项目共用的 Skynet 基础设施 → 进 `skynet_base/src/lualib/` 对应目录；
   - 单个业务体系内多节点共用（夹带平台协议、领域概念或部署约束） → 留在该业务仓的中间层或项目 `src/lualib/`，**严禁污染 `skynet_base`**。

---

## 三、`class()`、继承与纯模块表

- **有实例状态 → `require("class")()`**：服务本体、会话、连接池、编解码器等统一用 `class()`；**必须定义 `ctor`**，且所有实例字段都在 `ctor` 中显式声明（未初始化写 `self.xxx = nil`）。
- **继承基类 → `setmetatable(class(), { __index = Base })`**：若同时扩展服务命令表，命令白名单同样用 `setmetatable({ ... }, { __index = Base.commands })` 继承，并在子类 `init` 中显式调用 `Base.init(self)`。
- **无状态工具集合 → 纯模块表 `local M = {}`**：直接导出纯函数，不引入多余类实例。

---

## 四、Sumneko / LuaLS 注释约定

配合仓库根目录 [.luarc.json](../.luarc.json)（Lua 5.5）：

- 每个 `class()` 顶部写 `---@class <模块>.<类名>`（继承写 `: <父模块>.<父类>`），逐项列出 `---@field` 与中文用途；构造器签名写 `---@field new fun(self: ..., ...): ...`。
- 明确标注具体类型或字面量联合（如 `"running"|"closing"`），**避免笼统写 `table`**。
- 公开函数写 `---@param`、`---@return`（可空加 `?`）；中文注释写**原因、前置条件或并发边界**，不复述代码字面意思。

---

## 五、热更新编码规范

- 热更新只用于修复缺陷，不用于新增功能、公开接口、持久数据格式或第三方库升级。
- 长期对象必须方法、数据分离：实例只保存业务数据，方法放在由模块返回或显式登记的稳定类表中。
- 有实例的类表不得作为模块私有变量隐藏；实例的 metatable 必须指向这个稳定类表。
- 不在实例字段、模块局部变量或长期闭包中缓存方法函数。长期 callback 可以保存，但每次执行时应通过 `self:method()` 等稳定入口重新查找方法。
- 请求内局部变量、临时闭包和辅助函数可以正常使用；持久状态不得依赖模块局部变量或长期闭包保存。
- 可热修模块必须返回 table，顶层只做定义和依赖引用，不执行文件读写、网络请求、`skynet.call`、`coroutine.yield` 或修改共享数据。
- 热修缺陷修复不得改变公开方法名称、方法签名、类表层级或持久数据格式；函数体和私有辅助函数可以修改。
- 热更新时保持模块 table、类 table 和已有实例的 metatable 身份不变，只原位替换方法函数（`hotfix.reload` 会递归校验新旧导出表结构，不可增删字段、改类型或改非函数常量）。
- 不得依赖 `_G`、registry 或业务对象遍历来更新方法；不属于稳定方法表的引用必须改为动态查找、使用 `skynet.inject` 紧急处理或重启服务。
- `hotfix`、`preload`、`luaext/*`、`helper.hotfix_watch`、Skynet、`3rd/*`、C 模块和不可兼容的数据迁移不通过热更新处理（不可热修名单以 [hotfix.lua](../src/lualib/base/hotfix.lua) 为准）。

审查长期对象代码时，确认：实例字段是否只有数据、方法表是否可从模块定位、是否缓存了方法函数、热修前后接口和数据格式是否兼容。
