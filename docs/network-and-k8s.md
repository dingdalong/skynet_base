# 网络帧、协议编解码、集群与 K8s 编排

本手册索引网络通信层（`network/*` + 集群包装器）与平台控制面共用的 K8s 工具库（`k8s/*`），方便查清每层边界和调用入口。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 公共二进制帧打包/解包、`wire.json` 上限与 `app_id` 校验 | `require("network.frame")` | [frame.lua](../src/lualib/network/frame.lua) |
| WebSocket 大消息无协商透明分片与重组 | `require("network.fragments")` | [fragments.lua](../src/lualib/network/fragments.lua) |
| 应用内 Protobuf 哈希编解码与命名规则校验 | `require("network.protocol")` | [protocol.lua](../src/lualib/network/protocol.lua) |
| Skynet Cluster 监听、密钥读取、断连重连与应用代理 | `require("network.nodes")` | [nodes.lua](../src/lualib/network/nodes.lua) |
| 跨节点远程调用白名单拦截与大小包保序 | 模板自动接管 `clusteragent` / `clustersender` | [clusteragent.lua](../src/clusteragent.lua) · [clustersender.lua](../src/clustersender.lua) |
| K8s 应用 12 位哈希、资源名与标准标签 | `require("k8s.names")` | [names.lua](../src/lualib/k8s/names.lua) |
| 非阻塞调用 `kubectl` 与流式 `kubectl exec -i` | `require("k8s.kubectl")` | [kubectl.lua](../src/lualib/k8s/kubectl.lua) |
| 读取仓库不可变 `@sha256` 摘要与流式白名单解包 | `require("k8s.crane")` | [crane.lua](../src/lualib/k8s/crane.lua) |

---

## 一、网络帧、分片与协议要点

- **传输上限唯一真源**：`network.frame.limits()` 按需读取并缓存 `common/proto/wire.json`（模块顶层不做 I/O 以兼容热修）；所有分片与帧校验直接复用 `network.fragments`，不手写分包逻辑。
- **协议命名硬规则**：`network.protocol:validate()`（构建期由 `check_protocol.lua` 自动执行）要求对外 `*Req`/`*Res`/`*Ntf` 消息都以 `app_id` 的 PascalCase 开头、且 `Req`/`Res` 必须成对；所有服务在调用 `codec:init(app_id)` 时会自动复用主服务已加载的共享只读 Protobuf Schema。

---

## 二、Skynet Cluster 跨节点通信要点

- **白名单放行**：所有允许被其他节点调用的服务与命令，必须在接收方 `etc/cfg` 的 `cluster.exposed` 中显式声明，未登记的远程调用会被 [clusteragent.lua](../src/clusteragent.lua) 直接丢弃并报错。
- **大小包保序与防卡死**：[clusteragent.lua](../src/clusteragent.lua) 与 [clustersender.lua](../src/clustersender.lua) 已统一 `socket.lwrite = socket.write`（防止 >32 KiB 大包被小包插队或饿死），并为跨节点建连加上超时保护及关闭前 `shutdown`。
- **K8s Pod 重建后的重连**：跨节点 `rpc.call` 失败时，调用 `network.nodes.reconnect("<peer_name>")` 触发 `changenode`，清除可能滞留的旧连接。

---

## 三、K8s 编排库边界（仅平台控制面使用）

业务应用 Pod 零集群权限，以下 `k8s/*` 模块仅供控制面节点（`app_center`、`sandbox_manager`）复用：

- **`k8s.names`**：统一生成应用 12 位哈希、应用名、不可变内容哈希 Secret 名（`env_secret_name`）、PVC 名、沙盒网络策略名、沙盒 Pod 名、Service DNS 与标准标签，**禁止在业务代码里自行拼接资源名**。
- **`k8s.kubectl`**：底层经 `helper.process_runner` 非阻塞执行；`apply` / `create` 均通过 `0600` 临时文件传清单并在 `<close>` 自动删除；`get_json` 明确区分 `"not_found"` 与网络/API 故障，便于调用方做三态判断；`delete` 支持 `selector`、`wait`、`timeout`、`grace_period`、`force`。
- **`k8s.crane`**：`digest` 锁定仓库不可变 `@sha256` 引用；`export_paths` 经 `agent_archive` 流式仅落盘 `/opt/skynet/deploy.json` 与 `/opt/skynet/client/`，拒绝符号链接并限制文件数与总字节数。
