# 集群通信与网络层

本手册索引底座集群通信层（`network.nodes` 与 `clusteragent` / `clustersender` 包装器）的配置契约与 K8s 网络防坑边界。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| Skynet Cluster 监听与断连重连 | `require("network.nodes")` | [nodes.lua](../src/lualib/network/nodes.lua) |
| 跨节点远程调用鉴权分流与大小包保序 | 底座自动接管 `clusteragent` / `clustersender` | [clusteragent.lua](../src/clusteragent.lua) · [clustersender.lua](../src/clustersender.lua) |

---

## 一、必填 `cluster.auth` 与跨节点通信要点

- **显式声明 `cluster.auth`（无默认值）**：启用 `cluster` 配置段时必须显式填写 `cluster.auth`：
  - `"allowlist"`：适用于跨信任域或暴露给不可信应用的集群端口。所有允许被其他节点调用的服务与命令须在接收方 `etc/cfg` 的 `cluster.exposed` 中显式声明，未登记的远程调用会被 [clusteragent.lua](../src/clusteragent.lua) 直接丢弃并报错。
  - `"none"`：适用于全内网互信的节点间通信（如游戏服内网），免去每条消息的额外 `skynet.unpack` 鉴权开销；该模式**禁止**同时配置 `cluster.exposed`（配置即启动报错）。
- **大小包保序与防卡死**：无论哪种模式，[clusteragent.lua](../src/clusteragent.lua) 与 [clustersender.lua](../src/clustersender.lua) 均统一将 `socket.lwrite = socket.write`（防止 >32 KiB 大包被小包插队，详见 [SB-001](../LESSONS.md#sb-001)），并为跨节点建连加上有界超时保护及关闭前 `socket.shutdown`（详见 [SB-002](../LESSONS.md#sb-002)、[SB-003](../LESSONS.md#sb-003)）。
- **K8s Pod 重建后的重连**：跨节点 `rpc.call` 失败时，调用 `network.nodes.reconnect("<peer_name>")` 触发 `changenode`，清除可能滞留的旧连接。
