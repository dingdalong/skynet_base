# 通用工具库、原生 C 扩展与测试脚手架

本手册索引 `helper/*` 通用工具、共享 C 模块、构建期校验脚本与测试工具包，帮助快速定位已有轮子并避开常见运行坑。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| CSPRNG 随机数、SHA-256、scrypt、Hex/Base64、常量比对 | `require("helper.crypto")` | [crypto.lua](../src/lualib/helper/crypto.lua) |
| 确定性 32 位 FNV-1a 哈希 | `require("helper.hash").fnv1a32` | [hash.lua](../src/lualib/helper/hash.lua) |
| 加载、共享与编解码 Protobuf | `require("helper.protobuf")` | [protobuf.lua](../src/lualib/helper/protobuf.lua) |
| 多实例工作服务轮询 / 按键一致性路由 | `require("helper.service_pool")` | [service_pool.lua](../src/lualib/helper/service_pool.lua) |
| 非阻塞执行外部二进制或启动流式子进程 | `require("helper.process_runner")` | [process_runner.lua](../src/lualib/helper/process_runner.lua) |
| 读取镜像盖章后的发布号 | `require("helper.node_version").read` | [node_version.lua](../src/lualib/helper/node_version.lua) |
| 共享原生 C 模块（进程 / 文件补丁 / 加密 / 归档流） | `agent_process`、`agent_filesystem`、`agent_crypto`、`agent_archive` | [process.c](../native/process.c) · [filesystem.c](../native/filesystem.c) · [crypto.c](../native/crypto.c) · [archive.c](../native/archive.c) |
| 唯一路径真源与测试路径展开 | `etc/config.path`、`etc/export_path.lua` | [config.path](../etc/config.path) · [export_path.lua](../etc/export_path.lua) |
| 构建期校验与运维脚本 | `check_protocol`、`check_modules`、`stamp-version`、`check-submodules`、`console` | [check_protocol.lua](../deploy/check_protocol.lua) · [check_modules.lua](../deploy/check_modules.lua) · [stamp-version.sh](../deploy/stamp-version.sh) · [check-submodules.sh](../deploy/check-submodules.sh) · [console.sh](../deploy/console.sh) |
| 离线单测打桩、集成断言与网关测试客户端 | `testkit.modules`、`testkit.support`、`testkit.wire_protocol`、`testkit.gateway_socket` | [modules.lua](../tests/testkit/modules.lua) · [support.lua](../tests/testkit/support.lua) · [wire_protocol.lua](../tests/testkit/wire_protocol.lua) · [gateway_socket.lua](../tests/testkit/gateway_socket.lua) |
| 派生项目统一单测 Make 模板 | `include ../server_template/project.mk` | [project.mk](../project.mk) |

---

## 一、常用工具与原生层使用边界

- **优先用 Lua 封装层**：加解密与摘要统一走 `helper.crypto`（不直接拼 `agent_crypto` 与 `client.crypt`）；执行外部命令统一走 `helper.process_runner`（不直接裸调 `agent_process.spawn`）。
- **Protobuf 只在主服务加载一次**：主服务调 `helper.protobuf.load(...)`，子服务调 `helper.protobuf.attach()` 接入共享只读 schema，避免每个服务 VM 重复解析 `.proto`。
- **Skynet 内阻塞 I/O、进程派生与管道红线**：
  - 阻塞式 `io.popen`、`read`、`poll` 与 `wait` 会占住整个 Skynet 工作线程；服务内等待 I/O 须使用 Skynet 协程接口，调 `helper.process_runner.exec_binary` 时**必须传 `skynet = skynet`**。
  - 需要派生系统进程时沿用独立启动器 `process_launcher`，避免在多线程 Skynet 进程中直接 `fork` 后继续运行 Lua；回收子进程时按归属等待对应 PID。
  - 严禁在 Skynet 服务中对子进程管道调用 `skynet.socket.bind(fd)`（管道 EOF 后 Skynet 会将类型改写为 `SOCKET_TYPE_HALFCLOSE_READ`，导致 `force_close` 再次 `close(fd)` 与 `unistd.close` 双关误杀并发连接，详见 `L-161`）；须设为 `O_NONBLOCK` 后用 `unistd.read` + `skynet.sleep(1)` 排空，并由 `<close>` 守卫单次关闭。
- **进程级信号处理**：信号处理作用于整个进程，服务 VM 注册信号处理会影响同一节点的其他服务，须保留 Skynet 已有处理（例如用 `SIGHUP` 重新打开日志）。
- **跨端共享 C 核心**：`agent_process` 与 `agent_filesystem` 依赖 `common/native/agent_runtime/`，修改该 C 核心时必须同步核对客户端消费端。

---

## 二、测试脚手架与 `project.mk` 接入

- **派生项目单测复用**：在项目 `makefile` 中引入 `include ../server_template/project.mk`，即可直接获得 `template-images`、`dev-image`、`test` 目标（自动展开 `etc/config` 路径并挂载 `preload.lua`）；可用覆写变量为 `PROJECT_NAME`、`DEV_IMAGE`、`DEV_IMAGE_DEPS`、`TEST_DEV_IMAGE_DEP`、`POST_TEST_CMD`。
- **模块隔离打桩**：离线单元测试统一用 `testkit.modules` 的 `Scope.new(overrides)`（值为 `false` 表示清空缓存强制重载被测模块），并在 `after_each` 或 `finally` 调用 `scope:restore()`，避免测试间互相污染 `package.loaded`。
- **模板自身验证命令**：
  - `make -C server/server_template test`：跑共享 C 运行时测试 + 全部模板离线 Busted 单测。
  - `make -C server/server_template test-integration`：跑 6 项 Skynet 真实进程集成冒烟（protobuf 共享、探针、热修、服务生命周期与关服）。
