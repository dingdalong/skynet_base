# 服务生命周期、应用端点与节点内 RPC

本手册说明如何启动节点、编写标准 Skynet 服务与业务应用 Actor、发起节点内 RPC 及避免并发重入坑。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 启动独立节点、探针文件与逆序关服 | `require("node").init(fn)`、`node:launch`、`node:status` | [node.lua](../src/lualib/base/node.lua) |
| 统一服务托管壳与命令白名单 | 入口 [service/init.lua](../src/service/init.lua)；`require("service").start` | [service.lua](../src/lualib/base/service.lua) |
| 节点内服务间 RPC | `require("rpc")`：`call` / `call_timeout` / `call_no_timeout` / `send` | [rpc.lua](../src/lualib/base/rpc.lua) |
| 底座框架错误码（4 个核心码） | `require("base_error")`：`succ`/`call_fail`/`timeout`/`invalid_command` | [base_error.lua](../src/lualib/base/base_error.lua) |
| 统一结构化服务日志 | `require("log")`：`info`、`failure` | [log.lua](../src/lualib/base/log.lua) |

---

## 一、如何写一个标准 Skynet 服务

模板通过 [src/service/init.lua](../src/service/init.lua) 托管所有服务启动与派发，不需要手写 `skynet.start` / `skynet.dispatch`：

1. 在 `src/service/<service_name>/init.lua` 返回一个 `class()`，确保 `ctor` 声明全部实例字段。
2. 声明 `commands = { cmd = true, ... }` 布尔白名单；未在白名单的命令会被框架直接拒绝并返回 `error_code.invalid_command`。
3. 关服期间框架默认拒绝新业务；若仍需受理收尾或协调命令（如 App Center 的 `directory` 心跳和 `register`），在 `closing_commands` 中显式放行。
4. 对外命令方法的**第一个参数永远是 `context`**（`{ source, session }`），随后才是业务参数。
5. 实现可选生命周期方法：
   - `init(params)`：由 `node:launch` 同步调用，完成后服务进入 `ready` 状态。
   - `close()`：单阶段关服时由 `Node:close` 按启动**逆序**调用；框架会先执行 `close()`，再自动等待所有在途 `active_commands` 归零。
   - `status()`：自定义 `ready` 时的状态文案。

---

## 二、业务应用端点

`skynet_agent` 平台的 `platform.app_host`、`.app_endpoint` 与业务应用 Actor 契约维护在 [平台扩展层说明](../../platform_sdk/README.md)。

---

## 三、节点内 RPC 与并发重入避坑

- **统一用 `require("rpc")`，不要裸用 `skynet.call`**：
  - `rpc.call`：默认 300 ticks（3 秒）超时，适合常规调用；
  - `rpc.call_timeout`：嵌套调用时内层超时须小于外层，给上游留出返回业务错误的时间；
  - `rpc.call_no_timeout`：仅用于 `init`、`drain` 或不可中途丢弃的持久化写库；
  - `rpc.send`：异步单向投递，返回成功只代表进入 Skynet 队列。
- **总是检查返回值首位的错误码**（底座框架码来自 [base_error.lua](../src/lualib/base/base_error.lua)，业务项目可扩展自身错误码），失败分支必须用 `log.failure` 记录关键方法与标识。
- **防协程重入**：每次 `rpc.call*`、`skynet.sleep`、socket 读写都会让出协程；对同一业务主键（同一用户、应用或租约）的写操作必须用 `skynet.queue` 串行化，并用 Lua 5.5 `<close>` 守卫保证异常时释放锁计数或资源。
- **控制文件约定**：`node.init` 就绪后写 `<control_dir>/skynet-ready`，轮询 `<control_dir>/skynet-stop` 触发优雅关服，轮询 `<control_dir>/skynet-hotfix` 触发热修。
