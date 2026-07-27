---
title: "Redis 8.4 源码：主从复制 replication"
description: 从 replication.c 梳理 REPLICAOF、PSYNC 2.0 部分重同步、replication backlog 与 replicationFeedSlaves 命令传播
slug: redis-src-15-replication
date: 2026-08-12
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
series_order: 15
---

## 核心问题

主节点内存里的写命令，如何 **可靠、尽量增量** 地同步到 replica？`replication.c` 实现了从 **全量 RDB 快照** 到 **PSYNC 部分重同步**，再到 **持续命令流** 的完整状态机；读源码要抓住 offset、replication ID 与 backlog 三个概念。

---

## 角色与连接模型

| 角色 | 标识 | 典型状态 |
|------|------|----------|
| Master | `server.masterhost == NULL` | 维护 `server.slaves` 列表 |
| Replica | `REPLICAOF host port` | `server.repl_state` 状态机 |
| 双向 | 都是 `client` 结构 | replica 在 master 侧是特殊 slave client |

```mermaid
flowchart LR
  subgraph master [Master]
    KV[键空间]
    BL[repl_backlog 环形缓冲]
    SL[slaves 链表]
  end
  subgraph replica [Replica]
    KV2[键空间只读/读写]
    PS[repl_state 状态机]
  end
  KV -->|写命令| BL
  KV -->|replicationFeedSlaves| SL
  SL -->|RESP 命令流| PS
  PS --> KV2
  master -->|全量 RDB| replica
```

Replica 默认 **只读**（`replica-read-only yes`），应用可打读到 replica；写 replica 需显式关闭只读（运维场景）。

---

## 建立复制：REPLICAOF 与握手

`replicaofCommand` / `REPLICAOF host port`：

1. 断开旧 master 连接（若有）
2. 解析 host/port，异步 **连接 master**（`connectWithMaster`）
3. 发送 **`PING`** → **`AUTH`**（若配置）→ **`REPLCONF`** 能力协商
4. 发送 **`PSYNC`** 或旧版 **`SYNC`**

### REPLCONF 能力（部分）

| 能力 | 含义 |
|------|------|
| `listening-port` | replica 自己的端口（主从切换后其他节点可连） |
| `capa psync2` | 支持 PSYNC 2.0 |
| `capa eof` | RDB 以 EOF 标记结束，非固定长度 |
| `ACK` | replica 定期上报复制 offset（供 min-replicas 等） |

---

## 全量同步 vs 部分重同步

### 全量同步（SYNC / PSYNC ? -1）

触发条件：replica **首次连接**、backlog **不包含** replica 请求的 offset、replication ID 不匹配等。

```mermaid
sequenceDiagram
  participant R as Replica
  participant M as Master

  R->>M: PSYNC ? -1
  M->>M: bgsave 或直接 rdbSaveRio
  M->>R: +FULLRESYNC replid offset
  M->>R: RDB 流（rioConnIO）
  M->>R: 持续 replication stream
  R->>R: 清空/db 加载 RDB
  R->>R: 切换为 online，重放 stream
```

Master 可能 **fork BGSAVE** 或 **共用正在进行的 save**；RDB 通过 **独立连接** 或 **inline EOF** 发送，避免与命令流混淆。

### 部分重同步 PSYNC 2.0

Replica 发送：`PSYNC <replid> <offset>`

Master 检查 **repl_backlog** 是否仍持有从 `offset+1` 起的字节流：

- **命中** → `+CONTINUE`，仅补发 backlog 中缺失段 + 后续 live stream
- **未命中** → `+FULLRESYNC`，退回全量

| 概念 | 说明 |
|------|------|
| **Replication ID** | 实例「数据世代」标识，failover 提升 replica 会生成新 replid |
| **Master replication ID** | 主 ID；旧 ID 保留在 `replid2` 窗口内，便于短暂断连续传 |
| **Replication offset** | 主从共享的字节偏移，每条传播命令递增 |

---

## replication backlog

环形缓冲区 **`repl_backlog`**：

- 大小 `repl-backlog-size`（默认 1MB，生产常调大）
- Master 写命令传播时 **同时写入 backlog**
- offset 单调递增；覆盖最旧数据时，老 offset 无法 PSYNC

**运维含义**：网络闪断 ≤ backlog 可补窗口 → 不断全量；否则 **RDB 全量 + 高峰磁盘与 fork**。

---

## 命令传播：replicationFeedSlaves

Master 执行写命令后，在 `call()` 路径调用：

```c
void replicationFeedSlaves(list *slaves, int dictid, robj **argv, int argc) {
    listRewind(slaves, &li);
    while ((ln = listNext(&li))) {
        client *slave = listNodeValue(ln);
        /* 构造 RESP 多 bulk 写入 slave 输出缓冲 */
        addReplyMultiBulkLen(slave, argc);
        for (int j = 0; j < argc; j++)
            addReplyBulk(slave, argv[j]);
    }
    /* 同时写入 repl_backlog，更新 master_repl_offset */
}
```

要点：

- **与 AOF 同源**：都是 post-command 的 argv，但编码路径独立
- **单命令原子**：Lua/Functions/MULTI 在 `EXEC` 或脚本整体完成后传播
- **无盘 replica**：可配置 `repl-diskless-sync`，RDB 经 socket 直传不落 master 盘

### 输出缓冲与背压

每个 slave client 有 **输出缓冲**（软/硬限制）。Replica 消费慢 → 缓冲涨 → 超 `client-output-buffer-limit slave` → **断开复制**，避免拖垮 master。

`performEvictions` 后可能 flush slave 缓冲（`networking.c` 注释）——内存压力下复制与淘汰交互。

---

## Replica 端状态机（简化）

| 状态 | 行为 |
|------|------|
| `CONNECT` | 建立 TCP |
| `CONNECTING` | 等待连接完成 |
| `RECEIVE_PONG` | 握手 |
| `SEND_PSYNC` | 发送 PSYNC |
| `TRANSFER` | 接收 RDB |
| `CONNECTED` | 在线，接收命令流并重放 |

重放路径：**fake client** 或专用逻辑调用 `call()`，flags 标记 `REDIS_CALL_FROM_MASTER`，避免循环复制。

### 读写分离与 WAIT

- Replica 延迟 = 命令到达 master 到 replica 应用的时间差（`INFO replication` 的 `lag`）
- **`WAIT numreplicas timeout`**：阻塞直到 N 个 replica ACK offset，实现 **可控一致性**（非强一致，是「尽力同步到」）

---

## 故障转移与 Sentinel / Cluster 衔接

本篇聚焦 **replication.c 主从协议**；自动 failover 由 **Sentinel**（第 16 篇）或 **Cluster replica migration** 驱动：

- Sentinel 选举 replica → `REPLICAOF NO ONE` → 提升为新 master
- 其他 replica `REPLICAOF new_master`
- 新 master 新 replid，旧 replica 需 PSYNC 或全量

---

## 与持久化的交叉

| 交叉点 | 说明 |
|--------|------|
| RDB 格式 | 全量同步与 `rdb.c` 同一套序列化 |
| `repl-diskless-load` | Replica 边收 RDB 边加载（Redis 6+） |
| AOF | Replica 可开 AOF，本地持久化独立 |
| 无盘同步 | Master 无 RDB 文件时仍可通过 `rdbSaveRio` 到 socket |

---

## 关键配置

| 配置 | 建议理解 |
|------|----------|
| `repl-backlog-size` | 决定 PSYNC 窗口 |
| `repl-diskless-sync` | 大实例减少 master 磁盘写 |
| `min-replicas-to-write` | 配合 ACK，master 侧安全写 |
| `replica-serve-stale-data` | 断连期间是否仍服务读 |
| `client-output-buffer-limit slave` | 慢 replica 断开阈值 |

---

## 源码阅读路线

1. **`replicaofCommand`** → 连接入口
2. **`syncCommand` / `psyncCommand`** → 全量/增量分支
3. **`replicationFeedSlaves`** → 日常写传播
4. **`readSyncBulkPayload` / `loadRDB`** → replica 收 RDB
5. **`replicationCron`** → 定期 PING、ACK 检测

配合 **第 14 篇** RDB 与 **第 16 篇** Cluster/Sentinel，可拼出完整高可用图景。

---

## 小结

- 复制 = **全量 RDB**（冷启动对齐）+ **增量命令流**（日常同步）+ **backlog**（断线续传）。
- **`replicationFeedSlaves`** 是 master 写路径的「扇出点」，与 AOF 并列、互不替代。
- PSYNC 2.0 用 **replid + offset** 判断能否增量；backlog 太小是全量风暴的常见根因。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [RDB、AOF 持久化与 rio](/blog/redis-src-14-persistence/) |
| → 下一篇 | [Cluster、Sentinel、ACL 与 Tracking](/blog/redis-src-16-cluster/) |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照
