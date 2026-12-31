# 通用工具库、原生 C 扩展与测试脚手架

本手册索引底座 `helper/*` 通用工具、共享加密 C 模块、构建期校验脚本与测试工具包。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| CSPRNG 随机数、SHA-256、HMAC-SHA256、scrypt、RSA/ECDSA PEM 验签、AES-GCM、Base64/Hex、常量比对 | `require("helper.crypto")` | [crypto.lua](../src/lualib/helper/crypto.lua) |
| 确定性 32 位 FNV-1a 哈希 | `require("helper.hash").fnv1a32` | [hash.lua](../src/lualib/helper/hash.lua) |
| 单泵最小堆定时器（兼容热修、周期非重入保护与在途追踪） | `require("helper.timer")` | [timer.lua](../src/lualib/helper/timer.lua) |
| 按键串行执行队列与 `try_run` 背压 | `require("helper.keyed_queue")` | [keyed_queue.lua](../src/lualib/helper/keyed_queue.lua) |
| 单调时钟令牌桶限流器 | `require("helper.token_bucket")` | [token_bucket.lua](../src/lualib/helper/token_bucket.lua) |
| 快照安全、热修兼容的事件总线（含 `once`） | `require("helper.event_bus")` | [event_bus.lua](../src/lualib/helper/event_bus.lua) |
| 基于 Redis 的 `<close>` 分布式锁守卫 | `require("helper.redis_lock")` | [redis_lock.lua](../src/lualib/helper/redis_lock.lua) |
| 异步非阻塞 DNS 解析（hosts、`search`/`ndots`、IPv4/IPv6 回退与有界超时） | `require("helper.dns")` | [dns.lua](../src/lualib/helper/dns.lua) |
| 内部 HTTP 路由、HTTP 服务与 Prometheus 指标 | `helper.http_router` / `http_server` / `metrics` | 详见 [内部 HTTP 服务、指标采集与日志分级](http-and-metrics.md) |
| 加载、共享与编解码 Protobuf | `require("helper.protobuf")` | [protobuf.lua](../src/lualib/helper/protobuf.lua) |
| 多实例工作服务轮询 / 按键一致性路由 | `require("helper.service_pool")` | [service_pool.lua](../src/lualib/helper/service_pool.lua) |
| 读取镜像盖章后的发布号 | `require("helper.node_version").read` | [node_version.lua](../src/lualib/helper/node_version.lua) |
| 共享原生加密 C 模块与 `lua-utf8` 扩展 | `skynet_crypto`、`require("lua-utf8")` | [crypto.c](../native/crypto.c) · [toolchain.mk](../toolchain.mk) |
| 唯一路径真源与测试路径展开 | `etc/config.path`、`etc/export_path.lua` | [config.path](../etc/config.path) · [export_path.lua](../etc/export_path.lua) |
| 构建期校验与环境脚本 | `env-images`、`check_modules`、`stamp-version`、`check-submodules`、`console`、`check_globals` | [env-images.sh](../deploy/env-images.sh) · [check_modules.lua](../deploy/check_modules.lua) · [stamp-version.sh](../deploy/stamp-version.sh) · [check-submodules.sh](../deploy/check-submodules.sh) · [console.sh](../deploy/console.sh) · [check_globals.lua](../tools/check_globals.lua) |
| 离线单测打桩与基础集成断言 | `testkit.modules`、`testkit.support` | [modules.lua](../tests/testkit/modules.lua) · [support.lua](../tests/testkit/support.lua) |
| 派生项目统一单测 Make 模板 | `include ../skynet_base/project.mk` | [project.mk](../project.mk) |

---

## 一、常用工具与原生层使用边界

- **优先用 Lua 封装层**：加解密、摘要、RSA/ECDSA PEM 验签（`sign_pem`/`verify_pem`）、AES-GCM（`aes_gcm_encrypt`/`aes_gcm_decrypt`）与 RFC 2104 `hmac_sha256` 统一走 `helper.crypto`（不直接拼底层 C 模块与 `client.crypt`）；Unicode 显示宽度（`width`）、安全截断（`sub`）与大小写折叠（`fold`）通过 `require("lua-utf8")` 使用预编译的 `luautf8` 扩展。
- **定时、并发串行与事件解耦边界**：
  - `helper.timer` 使用单个 `skynet.fork` 泵循环 + 独立令牌 `skynet.sleep(chunk_ticks, token)` / `skynet.wakeup(token)`（分片整数 tick 防 `int32` 溢出），回调通过 `target[method]` 动态查找以兼容热修；`every` 周期任务内置 `in_flight` 非重入保护防止慢回调叠协程，`close(wait_timeout_sec?)` 支持有界等待在途回调排空。
  - `helper.keyed_queue` 基于 `skynet.queue` + 引用计数 + 共享 `<close>` 守卫实现按键串行化；`try_run` 按 `max_pending` 提供非阻塞背压且豁免同协程重入，**严禁**对等待队列加超时（否则破坏 `skynet.queue` 内部队列导致永久死锁）。
  - `helper.token_bucket` 默认使用 `skynet.now() / 100` 单调时钟并对回退 `dt` 钳制为 0，切勿混用墙上时间 `os.time()`。
  - `helper.event_bus` 在 `emit` 时遍历快照并检查 `active` 标记，支持 `once()` 一次性订阅（回调执行前即退订防递归重入）以及派发中途安全 `off` / `off_target` / `clear`，所有回调经 `xpcall` 隔离并按 `target[method]` 动态查找。
- **异步 DNS 与出站 HTTPS 避坑（[SB-005](../LESSONS.md#sb-005)）**：
  - 对域名发起出站 `socket.open` 前统一先用 `require("helper.dns").resolve(host, { timeout_ticks = ... })` 解析出纯 IP（`[::1]` 会自动剥离方括号），再传给 `socket.open(ip, port)`，避免在唯一网络线程触发同步 `getaddrinfo` 阻塞；TLS SNI/证书校验与 HTTP `Host` 头仍使用原始域名。
  - `helper.dns` 按「合法 IP 直通 → 自有 `hosts` → `resolv.conf` 的 `search`/`domain`/`ndots` 两轮（先全查 IPv4，全失败再查 IPv6）」解析。
  - **已知边界**：`Dns.configure({ resolv_conf, hosts })` 仅配置文件路径并清空本地文件缓存，其中 `hosts` 只影响本模块自己的查找，不会改动 `skynet.dns` 的全局 `DEFAULT_HOSTS`（测试需指定自定义上游 DNS 时，在首次查询前直接调用 `require("skynet.dns").server(host, port)`）；底层 `skynet.dns` 仅使用第一个 `nameserver` 且不支持 UDP 截断后的 TCP 重试。
  - Skynet 内置 `ltls.c` 客户端仍不校服务端 TLS 证书，业务项目须自行使用校验证书与主机名/IP 的 TLS 实现或走可信出口代理。
- **Protobuf 只在主服务加载一次**：主服务调 `helper.protobuf.load(...)`，子服务调 `helper.protobuf.attach()` 接入共享只读 schema，避免每个服务 VM 重复解析 `.proto`。
- **Skynet 内阻塞 I/O、进程派生与管道红线**：
  - 阻塞式 `io.popen`、`read`、`poll` 与 `wait` 会占住整个 Skynet 工作线程；服务内等待 I/O 须使用 Skynet 协程接口。
  - 需要派生系统进程时避免在多线程 Skynet 进程中直接 `fork` 后继续运行 Lua；回收子进程时按归属等待对应 PID。
  - 严禁在 Skynet 服务中对子进程管道调用 `skynet.socket.bind(fd)`（管道 EOF 后 Skynet 会将类型改写为 `SOCKET_TYPE_HALFCLOSE_READ`，导致 `force_close` 再次 `close(fd)` 与 `unistd.close` 双关误杀并发连接，详见 [SB-004](../LESSONS.md#sb-004)）；须设为 `O_NONBLOCK` 后用 `unistd.read` + `skynet.sleep(1)` 排空，并由 `<close>` 守卫单次关闭。
- **进程级信号处理**：信号处理作用于整个进程，服务 VM 注册信号处理会影响同一节点的其他服务，须保留 Skynet 已有处理（例如用 `SIGHUP` 重新打开日志）。

---

## 二、测试脚手架与 `project.mk` 接入

- **派生项目单测复用**：在项目 `makefile` 中引入 `include ../skynet_base/project.mk`（若上层项目另有中间层，可由中间层 `project.mk` 薄包装它），即可直接获得镜像与单测目标（默认 `DEV_BUILD_NETWORK=none` 兜底零联网构建）；可用覆写变量为 `REPOSITORY`、`BASE_DIR`、`BASE_DEV_IMAGE`、`PROJECT_NAME`、`DOCKERFILE`、`DOCKER_BUILD`、`DEV_IMAGE`、`DEV_IMAGE_DEPS`、`TEST_DEV_IMAGE_DEP`、`DEV_BUILD_ARGS`、`DEV_BUILD_NETWORK`、`EXTRA_TEST_PATHS`、`POST_TEST_CMD`。
- **模块隔离打桩**：离线单元测试统一用 `testkit.modules` 的 `Scope.new(overrides)`（值为 `false` 表示清空缓存强制重载被测模块），并在 `after_each` 或 `finally` 调用 `scope:restore()`，避免测试间互相污染 `package.loaded`。
- **底座自身验证命令**：
  - `make check`：一键执行底座完整门禁（纯净度与文档检查、镜像构建、单测、9 项集成冒烟、最小起手骨架验证、格式检查与隐式全局变量检查，与 CI 一致）。
  - `make test`：跑全部底座离线 Busted 单测。
  - `make test-integration`：跑 9 项 Skynet 真实进程集成冒烟（protobuf 共享、运行期热修、多层热修监听、服务生命周期、关服、跨节点 `cluster.auth`、HTTP/指标/辅助组件与 `network.rpc`、`skynet-console` 以及异步 DNS）。
  - `make test-example`：验证 `examples/minimal/` 最小三层起手骨架的运行冒烟与示例镜像构建。
  - `make check-format`：校验底座源码与配置格式。
  - `make check-globals`：使用 Lua 5.5 `global <const> *` 静态扫描全仓隐式写全局。
