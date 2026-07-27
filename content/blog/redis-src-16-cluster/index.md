---
title: "Redis 8.4 源码：Cluster、Sentinel、ACL 与 Tracking"
description: 从 cluster.c、sentinel.c、acl.c、tracking.c 梳理 16384 slot 分片、高可用 failover、访问控制与客户端缓存失效
slug: redis-src-16-cluster
date: 2026-08-13
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
series:
  - Redis 8.4 源码阅读
series_order: 16
---

## 核心问题

单机 Redis 之后，**水平扩展**（Cluster）、**自动故障转移**（Sentinel）、**多租户安全**（ACL）与 **客户端侧缓存一致性**（Tracking）分别落在哪些源码文件？它们如何挂在统一的 `processCommand` → `call()` 主链路上？

---

## 四模块在架构中的位置

```mermaid
flowchart TB
  Client[客户端] --> Net[networking.c]
  Net --> PC[processCommand]
  PC --> ACL[acl.c ACLCheckAllPerm]
  PC --> Cluster[cluster.c getNodeByQuery]
  PC --> Call[call 执行命令]
  Call --> Track[tracking.c 失效广播]
  subgraph HA [高可用]
    Sentinel[sentinel.c 监控与 failover]
    Repl[replication.c 主从]
  end
  Sentinel --> Repl
  Cluster --> Repl
```

| 模块 | 文件 | 解决什么问题 |
|------|------|--------------|
| Cluster | `cluster.c` + `cluster_legacy.c` / `cluster_asm.c` | 16384 slot 分片、迁移、重定向 |
| Sentinel | `sentinel.c` | 监控 master、选举、配置推送 |
| ACL | `acl.c` | 用户、命令/key/channel 权限 |
| Tracking | `tracking.c` | 服务端记录「谁读了什么 key」 |

---

## cluster.c：分片与路由

### Slot 计算

每个 key（含 `{hash tag}`）映射到 **0–16383** slot：

```
slot = CRC16(key) mod 16384
```

- **Hash tag**：`{user}:1001` 与 `{user}:1002` 同 slot，便于多 key 事务
- 集群 **不执行** 跨 slot 多 key 命令（`CROSSSLOT`），除非 key 同 slot

### 节点与槽位

每个 `clusterNode` 维护：

- 负责的 slot bitmap（16384/8 字节）
- 角色：master / replica
- 通过 **Cluster Bus**（`port + 10000`）Gossip 交换状态

```mermaid
flowchart LR
  Client -->|命令| NodeA[Node A]
  NodeA -->|slot 不在本节点| MOVED[MOVED / ASK 重定向]
  Client -->|重试| NodeB[Node B 负责 slot]
```

| 响应 | 场景 |
|------|------|
| **MOVED** | slot 已永久迁移到新节点 |
| **ASK** | 迁移进行中，临时 Import 节点处理 |
| **TRYAGAIN** | 节点 fail 或 slot 不可用 |

### 命令入口 `getNodeByQuery`

在 `processCommand` 早期：

1. 解析命令涉及的所有 key 的 slot
2. 若 **本节点非 slot owner** → 返回 MOVED/ASK
3. 若 **迁移中 importing/migrating** → 特殊 ASK 逻辑
4. 读命令可路由到 **replica**（`READONLY`、`RO` 命令标记）

Redis 8.x 存在 **legacy** 与 **ASM** 等集群实现路径，读 `cluster.c` 时注意 `#ifdef` 与配置 `cluster-enabled`；主线仍是 **Gossip + 手动/自动 failover**。

### 故障检测与 failover

- 节点间 **PFAIL / FAIL** 标记（主观/客观下线）
- Master 下线 → 其 replica **选举** 提升（与 Sentinel 不同，Cluster **内置** failover）
- 槽位迁移：`CLUSTER SETSLOT` / `redis-cli --cluster reshard`

---

## sentinel.c：Redis 高可用

Sentinel **不是独立二进制**，而是 `redis-server sentinel.conf --sentinel` 下的 **特殊模式**（`server.sentinel_mode`）。

### 核心职责

| 功能 | 实现要点 |
|------|----------|
| 监控 | 定期 PING master/replica/sentinel |
| 主观下线 | SDOWN：单个 Sentinel 认为实例无响应 |
| 客观下线 | ODOWN：足够数量 Sentinel 同意 |
| Failover | 选举 leader Sentinel → 选 replica → `SLAVEOF NO ONE` |
| 配置发布 | 客户端 `SENTINEL get-master-addr-by-name` |

```mermaid
sequenceDiagram
  participant S as Sentinel
  participant M as Master
  participant R as Replica

  S->>M: PING
  M--xS: 超时
  S->>S: +sdown master
  S->>S: 协商 odown + 选举 leader
  S->>R: SLAVEOF NO ONE
  R->>R: 提升为新 Master
  S->>R: 通知其他 Replica REPLICAOF 新 Master
```

### 与 replication.c 的关系

Sentinel **不实现复制协议**，只通过 **发送 Redis 命令** 操作实例（`REPLICAOF`、`CONFIG SET` 等）。读 `sentinel.c` 重点是 **状态机**（`sentinelRedisInstance`）与 **定时事件**（`sentinelTimer`）。

### 生产模式

| 方案 | 适用 |
|------|------|
| Sentinel + 主从 | 单分片、需 HA、客户端支持 Sentinel |
| Cluster | 数据分片 + 内置 failover |
| 云托管 | 控制面替代 Sentinel |

---

## acl.c：访问控制列表

Redis 6 起默认启用 ACL；每个 **user** 独立权限集。

### 用户模型

```text
user default on >password ~* &* +@all
user app    on >secret ~app:* -flushall +@read +set +get
```

| 规则前缀 | 含义 |
|----------|------|
| `+cmd` / `-cmd` | 允许/禁止命令 |
| `+@read` / `+@write` | 命令类别 |
| `~pattern` | 可访问 key 模式（`allkeys` 用 `~*`） |
| `&channel` | Pub/Sub channel 模式 |
| `>` / `#` | 密码 / SHA256 哈希 |

### 检查点 `ACLCheckAllPerm`

在 `processCommand` **解析完 argv 后、执行前**：

1. 用户是否 enabled、是否通过 AUTH
2. 命令是否在允许列表
3. **所有 key 参数** 是否匹配 `~` 模式
4. **channel 参数**（SUBSCRIBE 等）是否匹配 `&`

失败 → ACL 错误 + 可选 **ACL LOG** 审计条目。

### 与脚本/模块

- Lua/Functions 以 **调用者 user** 身份执行 `redis.call`
- 模块命令注册时可声明 key 位置，纳入 ACL key 检查

---

## tracking.c：客户端缓存失效

Redis 6 **Client-side caching**：客户端本地缓存值，服务端在 key **变更时推送 invalidation**。

### 启用

```
CLIENT TRACKING ON [REDIRECT client-id] [BCAST] [PREFIX prefix] ...
```

| 模式 | 行为 |
|------|------|
| **Default** | 记录「哪个 client 读了哪个 key」 |
| **BCAST** | 按 prefix 订阅，不记录 per-key 表（省内存） |

### 失效路径

写命令修改 key 后 → `trackingInvalidateKey()`：

1. 查 **Tracking table**（radix tree / dict 结构，key → client 集合）
2. 向相关 client 发送 **invalidation 消息**（需 RESP3 或专门连接）
3. 客户端收到后淘汰本地缓存

与 **键空间通知** 不同：Tracking 面向 **客户端本地缓存协议**，不是通用 Pub/Sub 业务事件。

### 与内存、复制

- Tracking 表占用额外内存；大读多写场景需评估
- Replica 上 Tracking 行为与 `CLIENT TRACKING` 在复制链接上的 REDIRECT 有关——读源码时注意 `CLIENT` 命令 flags

---

## 四者协作场景

| 场景 | 涉及模块 |
|------|----------|
| 集群内 App 只读缓存 | Cluster 路由 + Tracking 失效 + ACL 限 key |
| 多租户 SaaS | ACL user per tenant + 单 Cluster |
| 主从 + 自动切换 | Sentinel + replication，无 Cluster |
| 跨机房 | Cluster + 副本分布 + `cluster-require-full-coverage` |

---

## 源码阅读建议

| 文件 | 入口函数 |
|------|----------|
| `cluster.c` | `clusterInit`、`getNodeByQuery`、`clusterCommand` |
| `sentinel.c` | `initSentinel`、`sentinelHandleRedisInstance`、`sentinelFailoverSelectSlave` |
| `acl.c` | `ACLInit`、`ACLCheckAllPerm`、`aclCommand` |
| `tracking.c` | `enableTracking`、`trackingInvalidateKey` |

Cluster 8.x 若启用 ASM，对照 `cluster_asm.c` 看 slot 分配算法差异；面试仍以 **16384 slot + MOVED/ASK** 为主。

---

## 小结

- **Cluster** 在命令前加 **slot 路由层**，实现水平扩展；**Sentinel** 在复制之上加 **监控与选举**，二者可独立选用。
- **ACL** 在 `processCommand` 统一拦截，是生产多租户的基线能力。
- **Tracking** 在写路径后追加 **失效通知**，把一致性责任部分下放到客户端缓存。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [主从复制 replication](/blog/redis-src-15-replication/) |
| → 下一篇 | [内存淘汰、碎片整理与 I/O 线程](/blog/redis-src-17-memory/) |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照
