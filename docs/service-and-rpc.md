# 服务生命周期与节点内 RPC

本手册说明如何启动独立节点、编写标准 Skynet 服务、使用框架错误码、发起节点内 RPC 及避免并发重入坑。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 启动独立节点、探针文件、指标聚合与逆序关服 | `require("node").init(fn)`、`node:launch` / `launch_indexed`、`status` / `metrics` / `set_log_level` / `list_services` | [node.lua](../src/lualib/base/node.lua) |
| 统一服务托管壳、命令白名单与内建运行指标 | 入口 [service/init.lua](../src/service/init.lua)；`require("service").start` | [service.lua](../src/lualib/base/service.lua) |
| 节点内服务间 RPC | `require("rpc")`：`call` / `call_timeout` / `call_no_timeout` / `send` | [rpc.lua](../src/lualib/base/rpc.lua) |
| 底座框架错误码（4 个核心码） | `require("base_error")`：`succ`/`call_fail`/`timeout`/`invalid_command` | [base_error.lua](../src/lualib/base/base_error.lua) |
| 统一分级结构化服务日志 | `require("log")`：`debug`/`info`/`warn`/`error`/`failure`/`set_level`/`get_level` | [log.lua](../src/lualib/base/log.lua) |

---

## 一、如何写一个标准 Skynet 服务

底座通过 [src/service/init.lua](../src/service/init.lua) 托管所有服务启动与派发，不需要手写 `skynet.start` / `skynet.dispatch`：

1. 在 `src/service/<service_name>/init.lua` 返回一个 `class()`，确保 `ctor` 声明全部实例字段。
2. 声明 `commands = { cmd = true, ... }` 布尔白名单；未在白名单的命令会被框架直接拒绝并返回 `base_error.invalid_command`。
3. 关服期间框架默认拒绝新业务；若仍需受理收尾或协调命令，在 `closing_commands` 中显式放行（该命令必须同时声明在 `commands` 白名单中）。
4. 对外命令方法的**第一个参数永远是 `context`**（`{ source, session }`），随后才是业务参数。
5. 实现可选生命周期方法与可观测性钩子：
   - `init(params)`：由 `node:launch` 同步调用（当 `count > 1` 或使用 `node:launch_indexed` 时，自动向 `params` 浅拷贝注入 `index = i`），完成后服务进入 `ready` 状态。
   - `begin_close()`：可选的关服前通知钩子，在服务进入 `closing` 状态（已开始拒绝新业务）之后、等待在途 `active_commands` 归零之前调用；仅用于置位标志或唤醒长耗时命令使其尽快退出，不得发起 RPC，且须支持关服失败后人工重试时重复调用；其抛错仅记日志，不影响后续排空与 `close()`。
   - `close()`：单阶段关服时由 `Node:close` 按启动**逆序**逐个调用；框架会先拒绝新业务、调用可选的 `begin_close()` 并等待已受理的在途 `active_commands` 归零，再执行 `close()`（并在 `close()` 期间若有 `closing_commands` 在途时收尾等待其归零）。若 `close()` 失败，服务进入 `failed` 态并允许所有者再次调用 `close` 重试；一旦成功进入 `closed` 态则永不重复执行。
   - `status()`：自定义 `ready` 时的状态文案。
   - `metrics(service_label)`：可选非让出指标钩子，返回 `helper.metrics` 实例或导出数组，与框架内建命令/内存指标自动合并（详见 [内部 HTTP 服务、指标采集与日志分级](http-and-metrics.md)）。
6. 框架默认提供内建命令 `status`、`metrics` 与 `set_log_level`：其中 `status` 始终由框架优先拦截（服务 `ready` 时调用无 `context` 参数的 `instance:status()`），而 `metrics` 与 `set_log_level` 若在 `commands` 中显式声明同名命令，框架会让位给服务自身实现。

---

## 二、底座框架错误码约定

- [base_error.lua](../src/lualib/base/base_error.lua) 仅冻结底座直接使用的 4 个具体数值：`succ = 1`、`call_fail = 17`、`timeout = 18`、`invalid_command = 19`；未来如底座新增框架码，统一取 `900–999` 段，不侵占上层业务错误码段。
- 上层项目自行维护业务错误码枚举，并复用上述 4 个框架码数值。

---

## 三、节点内 RPC 与并发重入避坑

- **节点内统一用 `require("rpc")`，跨节点统一用 `require("network.rpc")`（见 [集群通信与网络层](network.md)），不要裸用 `skynet.call`**：
  - `rpc.call`：默认 300 ticks（3 秒）超时，适合常规调用；
  - `rpc.call_timeout`：嵌套调用时内层超时须小于外层，给上游留出返回业务错误的时间；
  - `rpc.call_no_timeout`：仅用于 `init`、优雅排空或不可中途丢弃的持久化写库；
  - `rpc.send`：异步单向投递，返回成功只代表进入 Skynet 队列。
- **总是检查返回值首位的错误码**（成功为 `base_error.succ`），失败分支必须用 `log.failure` 记录关键方法与标识。
- **防协程重入**：每次 `rpc.call*`、`skynet.sleep`、socket 读写都会让出协程；对同一业务主键的写操作优先复用 `helper.keyed_queue`（基于 `skynet.queue` + `<close>` 守卫）。
- **控制文件与容器信号约定**：`node.init` 就绪后写 `<control_dir>/skynet-ready`，轮询 `<control_dir>/skynet-stop` 触发优雅关服，轮询 `<control_dir>/skynet-hotfix` 触发热修。`runtime` 镜像默认经 `deploy/entrypoint.sh` 启动：启动前先清理残留的 `skynet-ready`/`skynet-stop`，并将容器 `SIGTERM`/`SIGINT` 直接翻译为写入 `skynet-stop` 且不强杀进程；`node.init` 不删 `skynet-stop`，因此启动途中收到的停机信号会在就绪后自然触发关服。开始关服时立即删除 `skynet-ready`；若某个服务关闭失败，立即停止关闭后续依赖服务并保持进程存活、输出失败日志（同时触发已注册的告警钩子），同时清理关服期间残留的重复 `skynet-stop`，待人工修复依赖后再次写入 `skynet-stop` 或调用 `console.sh stop` 从失败处继续（已成功关闭的服务直接跳过），全部成功后以退出码 `0` 退出。
