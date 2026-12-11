# 集群通信与网络层

本手册索引底座集群通信层（`network.nodes`、`network.rpc` 与 `clusteragent` / `clustersender` 包装器）的配置契约与 K8s 网络防坑边界。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| Skynet Cluster 监听与断连重连 | `require("network.nodes")` | [nodes.lua](../src/lualib/network/nodes.lua) |
| 统一本地与跨节点有界超时 RPC、异步推送与并行扇出 | `require("network.rpc")` | [rpc.lua](../src/lualib/network/rpc.lua) |
| 跨节点远程调用鉴权分流与大小包保序 | 底座自动接管 `clusteragent` / `clustersender` | [clusteragent.lua](../src/clusteragent.lua) · [clustersender.lua](../src/clustersender.lua) |

---

## 一、必填 `cluster.auth` 与跨节点通信要点

- **显式声明 `cluster.auth`（无默认值）**：启用 `cluster` 配置段时必须显式填写 `cluster.auth`：
  - `"allowlist"`：适用于跨信任域或暴露给不可信应用的集群端口。所有允许被其他节点调用的服务与命令须在接收方 `etc/cfg` 的 `cluster.exposed` 中显式声明，未登记的远程调用会被 [clusteragent.lua](../src/clusteragent.lua) 直接丢弃并报错。
  - `"none"`：适用于全内网互信的节点间通信（如游戏服内网），免去每条消息的额外 `skynet.unpack` 鉴权开销；该模式**禁止**同时配置 `cluster.exposed`（配置即启动报错）。
- **大小包保序与防卡死**：无论哪种模式，[clusteragent.lua](../src/clusteragent.lua) 与 [clustersender.lua](../src/clustersender.lua) 均统一将 `socket.lwrite = socket.write`（防止 >32 KiB 大包被小包插队，详见 [SB-001](../LESSONS.md#sb-001)），并为跨节点建连加上有界超时保护及关闭前 `socket.shutdown`（详见 [SB-002](../LESSONS.md#sb-002)、[SB-003](../LESSONS.md#sb-003)）。
- **K8s Pod 重建后的重连**：跨节点 RPC 失败时，调用 `network.nodes.reconnect("<peer_name>")` 触发 `changenode`，并配合 `network.rpc.invalidate("<peer_name>")` 清理滞留代理缓存。

---

## 二、统一本地 / 跨节点 RPC 门面（`network.rpc`）

- **统一目标抽象**：`target` 可直接传本地地址（`string|integer`，如 `".main"`）或由 `network.rpc.remote(node, service)` 构造的远端目标 `{ node = "...", service = "@..." }`。
- **有界超时调用**：`call`（默认 300 ticks）、`call_timeout(target, timeout_ticks, method, ...)` 与 `call_no_timeout` 均按 `node .. "\0" .. service` 缓存远端代理句柄；其中 `call`、`call_timeout` 与 `select_call` 在未命中缓存时经 `skynet.request` 向 `clusterd` 有界解析代理并从超时预算中扣减耗时，底层走 `base/rpc` 统一有界等待，**严禁**裸调无超时的 `cluster.call`。
- **非阻塞单向发送**：`network.rpc.send(target, method, ...)` 本地走 `base/rpc.send`，远端直接调用非让出的 `cluster.send(node, service, method, ...)`（不传 `"lua"` 协议参数，由远端 `clusteragent` 按 `lua` 协议投递）。
- **并行扇出**：`network.rpc.select_call(targets, timeout_ticks?, method, ...)` 基于 `skynet.request` 立即并发派发本地与已缓存远端目标，同时并行解析未缓存远端代理——任一代理就绪即按剩余超时预算派发对应 RPC，避免单个挂起远端队头阻塞健康目标，按原键返回 `{ code, value, values }`。
- **热修与失效**：代理缓存 `_proxies` 在热更新时复用同一表引用；节点重建后调用 `invalidate(node)` 或 `clear_cache()` 刷新代理。
