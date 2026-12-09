# 集群通信与网络层

本手册索引底座集群通信层（`network.nodes` + 集群包装器）；`skynet_agent` 平台专用的二进制帧、分片、协议前缀校验与 K8s 控制面编排库见 [平台扩展层说明](../../platform_sdk/README.md)。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| Skynet Cluster 监听与断连重连 | `require("network.nodes")` | [nodes.lua](../src/lualib/network/nodes.lua) |
| 跨节点远程调用白名单拦截与大小包保序 | 底座自动接管 `clusteragent` / `clustersender` | [clusteragent.lua](../src/clusteragent.lua) · [clustersender.lua](../src/clustersender.lua) |

---

## 一、Skynet Cluster 跨节点通信要点

- **白名单放行**：启用白名单模式时，所有允许被其他节点调用的服务与命令须在接收方 `etc/cfg` 的 `cluster.exposed` 中显式声明，未登记的远程调用会被 [clusteragent.lua](../src/clusteragent.lua) 直接丢弃并报错。
- **大小包保序与防卡死**：[clusteragent.lua](../src/clusteragent.lua) 与 [clustersender.lua](../src/clustersender.lua) 已统一 `socket.lwrite = socket.write`（防止 >32 KiB 大包被小包插队或饿死），并为跨节点建连加上超时保护及关闭前 `shutdown`。
- **K8s Pod 重建后的重连**：跨节点 `rpc.call` 失败时，调用 `network.nodes.reconnect("<peer_name>")` 触发 `changenode`，清除可能滞留的旧连接。
