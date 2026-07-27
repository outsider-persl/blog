---
title: "Redis 8.4 源码：内存淘汰、碎片整理与 I/O 线程"
description: 从 evict.c、defrag.c、lazyfree.c、iothread.c、latency.c 梳理 maxmemory 策略、主动 defrag、异步释放与读写分离及延迟诊断
slug: redis-src-17-memory
date: 2026-08-14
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
series_order: 17
---

## 核心问题

Redis 声明 **maxmemory** 后如何 **淘汰 key**？大 key 删除为何用 **UNLINK** 而非 **DEL**？jemalloc 下 **active defrag** 如何边跑边服务？8.x **I/O 线程** 与主线程如何分工？这些问题的答案分散在 `evict.c`、`lazyfree.c`、`defrag.c`、`iothread.c`，并由 `latency.c` 量化尖刺。

---

## 内存管理全景

```mermaid
flowchart TB
  subgraph main [主线程]
    Write[写命令 setKey]
    Write --> Evict[performEvictions]
    Write --> Expire[activeExpireCycle]
    Cron[serverCron] --> Defrag[activeDefragCycle]
  end
  subgraph bio [bio 线程]
    LF[lazyfree 释放大对象]
    FSYNC[AOF fsync]
  end
  subgraph io [I/O 线程]
    Read[读 socket → querybuf]
    WriteBuf[写 reply → socket]
  end
  DEL[DEL / UNLINK / FLUSHALL ASYNC] --> LF
  Evict --> DEL
```

| 模块 | 文件 | 职责 |
|------|------|------|
| 用量统计 | `zmalloc.c` | `INFO memory`、与 maxmemory 比较 |
| 淘汰 | `evict.c` | 超限时按策略删 key |
| 异步释放 | `lazyfree.c` + `bio.c` | 大对象后台 free |
| 碎片整理 | `defrag.c` | jemalloc 主动搬迁 |
| I/O 多线程 | `iothread.c` | 读写与命令执行分离 |
| 延迟诊断 | `latency.c` | fork、fsync、eviction 等采样 |

---

## evict.c：maxmemory 与淘汰策略

### 触发点

在 **写路径**（如 `processCommand` 内准备执行写命令前）调用 `performEvictions()`：

```c
int performEvictions(void) {
    if (server.maxmemory == 0) return EVICT_OK;
    if (getMaxmemoryState(...) <= 0) return EVICT_OK;

    /* 循环采样删除，直到内存低于 maxmemory 或无法继续 */
    while (mem_freed < mem_tofree) {
        evictionPoolPopulate(...);
        /* 从 eviction_pool 取 idle 最大的 key 删除 */
    }
    return can_allocate ? EVICT_OK : EVICT_FAIL;
}
```

返回 `EVICT_FAIL` 且策略为 **noeviction** → 写命令报错 `OOM command not allowed`。

### 策略一览

| `maxmemory-policy` | 行为 |
|--------------------|------|
| **noeviction** | 不淘汰，拒绝写 |
| **allkeys-lru** | 全库 LRU 采样淘汰 |
| **allkeys-lfu** | 全库 LFU（Redis 4+） |
| **volatile-lru** | 仅有过期时间的 key 中 LRU |
| **volatile-lfu** | 仅 TTL key 中 LFU |
| **allkeys-random** | 随机 key |
| **volatile-random** | 随机 TTL key |
| **volatile-ttl** | 淘汰 TTL 最短 |

### LRU / LFU 在 redisObject 上

- **LRU**：`robj->lru` 存 **idle 时间**（相对 clock）
- **LFU**：同一字段编码 **访问计数 + 衰减**（`lfu-log-factor` 等配置）

无需维护全局 LRU 链表——Redis 用 **近似 LRU**。

### evictionPool：16 槽采样池

每次淘汰 **不扫全库**：

1. 从随机 db 的 dict **随机抽 N 个 key**（`maxmemory-samples` 默认 5）
2. 放入 **eviction pool**（16  entry），按 idle 排序
3. 删 pool 中 **最该淘汰** 的一个
4. 重复直到内存达标或 pool 空

这是 **O(1) 均摊** 的实用近似，面试常问「Redis LRU 是否精确」——答 **否，是采样近似**。

### 与 lazyfree 联动

淘汰删除大 key 时走 **`dbAsyncDelete` / UNLINK 路径**，避免主线程 free 巨型 hash 阻塞（见下节）。

---

## lazyfree.c：异步释放

### 动机

`DEL bigkey` 若在主线程 **递归 free** 百万 field 的 Hash，事件循环可能 **卡顿数百 ms**。

### UNLINK 语义

```
UNLINK key  →  立即从 dict 摘除（对其他命令不可见）
            →  robj 提交 bio LAZY_FREE 队列异步 zfree
```

```c
void freeObjAsync(robj *key, robj *obj) {
    bioCreateLazyFreeJob(freeObj, obj, ...);
}
```

| 命令/配置 | 行为 |
|-----------|------|
| `UNLINK` | 显式异步 |
| `lazyfree-lazy-user-del yes` | `DEL` 也走异步 |
| `FLUSHALL ASYNC` | 整库异步释放 |
| `lazyfree-lazy-eviction yes` | 淘汰时也异步 |

### 线程安全

- 主线程：**只**从 dict 删指针，refcount 移交 bio
- bio 线程：执行 `freeObj`、释放 quicklist/listpack 等

`INFO` 中 `lazyfree_pending_objects` 可观察积压。

---

## defrag.c：主动碎片整理

### 背景

频繁更新导致 jemalloc **外部碎片**：`used_memory` 不高但 **RSS 虚高**，系统 OOM killer 风险上升。

### 机制

配置 `activedefrag yes` 后，`serverCron` 调用 `activeDefragCycle()`：

- 每个 cycle **限量** CPU（`active-defrag-cycle-min/max`）
- 扫描 db，对 **可搬迁** 的 robj / dict / skiplist 等分配新块并更新指针
- **仅 jemalloc** 有效（Linux 生产常见）；macOS libc malloc 无此路径

```c
void activeDefragCycle(void) {
    if (!server.active_defrag_running) return;
    /* 逐步 defrag，时间片用完即停 */
}
```

### 与复制、持久化

Defrag **移动内存** 但不改 logical key 语义；期间持有适当锁/暂停策略（读源码看 `defragLater` 等标记）。与 **RDB fork** 叠加时仍可能放大 COW——运维上常 **低峰开启 defrag**。

---

## iothread.c：I/O 线程读写分离

Redis 6 引入、8.x 继续演进：**命令仍在主线程执行**，I/O 线程负责 **socket 读写**。

### 模型

```
io-threads 4  →  4 个工作线程 + 1 主线程（默认共 5）
```

| 阶段 | 负责线程 |
|------|----------|
| 读客户端字节 → `querybuf` | I/O 线程 |
| `processInputBuffer` → `processCommand` → `call` | **主线程** |
| 回复写入 `client` 输出缓冲 | 主线程 |
| 输出缓冲 → socket | I/O 线程（`writeToClient` 分配） |

```mermaid
sequenceDiagram
  participant IO as I/O 线程
  participant Main as 主线程
  participant Sock as Socket

  IO->>Sock: read()
  IO->>Main: 标记 client 可读
  Main->>Main: processCommand / call
  Main->>IO: 待写 client 列表
  IO->>Sock: write()
```

### 关键 API

- `initThreadedIO()`：创建线程、初始化锁
- `sendPendingClientsToIOThreads()`：负载均衡待写 client
- `processClientsOfAllIOThreads()`：主线程收割 I/O 线程读到的数据

**注意**：`io-threads-do-reads yes` 才启用读多线程；仅写多线程也能减轻 reply 大包压力。

### 限制

- 单命令执行仍 **单线程**——I/O 多线程 **不** 等于多核线性扩展
- **`UNSAFE`** 模块/某些阻塞路径需与 I/O 线程协调（见 `module.c` flags）

---

## latency.c：延迟监控

### 用途

记录 **事件类型 → 时间序列**，用于 `LATENCY DOCTOR` / `LATENCY GRAPH`。

```c
void latencyAddSample(const char *event, int64_t latency);
```

| 事件名（示例） | 来源 |
|----------------|------|
| `command` | 慢命令 |
| `fast-command` | 超阈值的快命令 |
| `fork` | BGSAVE / BGREWRITEAOF |
| `aof-fsync` | appendfsync |
| `eviction` | 淘汰尖刺 |
| `expire-cycle` | 主动过期 |

### 使用

```text
LATENCY LATEST
LATENCY HISTORY command
LATENCY DOCTOR    # 人类可读诊断摘要
LATENCY RESET
```

在 `call()` 入口/出口用 `latencyStartMonitor` / `latencyEndMonitor` 包裹，与 **slowlog** 互补：slowlog 记 **具体命令**，latency 记 **系统级事件分布**。

---

## 交叉场景排障

| 现象 | 可能模块 | 排查 |
|------|----------|------|
| 写突然 OOM | evict + noeviction | 改策略或扩容 |
| 延迟周期尖刺 | evict / expire / fsync | LATENCY GRAPH |
| RSS >> used | defrag | `activedefrag`、jemalloc 统计 |
| 删大 key 卡顿 | lazyfree 未开 | 用 UNLINK、开 lazy-eviction |
| QPS 高但 CPU 单核满 | iothread | 适当 `io-threads`，仍受限于主线程 |
| fork 慢 | persistence + 大实例 | 降低 save 频率、diskless |

---

## 小结

- **evict.c** 用 **采样池** 近似 LRU/LFU，在写路径前腾出 headroom。
- **lazyfree.c** 把 **大 free** 移到 bio，是「逻辑已删、物理稍后」的经典单线程优化。
- **defrag.c** 在 jemalloc 下 **渐进搬迁**，对抗 RSS 膨胀。
- **iothread.c** 只 offload **I/O**，命令语义仍单线程；**latency.c** 给出量化证据链。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [Cluster、Sentinel、ACL 与 Tracking](/blog/redis-src-16-cluster/) |
| → 下一篇 | [Redis 模块系统 Module API](/blog/redis-src-18-module/) |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照
