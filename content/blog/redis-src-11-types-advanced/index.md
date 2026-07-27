---
title: "Redis 8.4 源码：高级类型 Set、ZSet、Stream"
description: intset 与 dict 的 Set，skiplist+dict 的 ZSet，Stream 的 rax 与消费组
slug: redis-src-11-types-advanced
date: 2026-08-08
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - Set
  - ZSet
  - Stream
series:
  - Redis 8.4 源码阅读
series_order: 11
---

## 核心问题

Set 要去重、ZSet 要排序、Stream 要持久日志与消费组——三种需求对应三种经典结构：**intset / dict**、**skiplist + dict**、**rax + listpack**。Redis 如何在单一 robj 框架下实现它们，并在规模增长时自动升级 encoding？

## 三类型对比

```mermaid
flowchart TD
  subgraph Set
    IS[intset 有序整数数组]
    HT1[dict value=NULL]
  end
  subgraph ZSet
    LP[listpack member+score]
    SL[skiplist + dict]
  end
  subgraph Stream
    RX[rax: ID → listpack]
    CG[Consumer Groups + PEL]
  end
```

| 类型 | 文件 | 核心操作 | 典型复杂度 |
|------|------|----------|------------|
| Set | `t_set.c`, `intset.c` | 成员判定、集合运算 | O(1) 均摊 |
| ZSet | `t_zset.c` | 按 score/rank 范围 | O(log N) |
| Stream | `t_stream.c`, `rax.c` | 追加、按 ID 读、消费组 | O(log N) |

## Set：无序不重复集合

### 双编码

| encoding | 条件 | 结构 |
|----------|------|------|
| `OBJ_ENCODING_INTSET` | 全整数且在 intset 范围 | 有序 int32/int64 数组 |
| `OBJ_ENCODING_HT` | 非整数或超大小 | dict，value 固定 NULL |

```c
void saddCommand(client *c) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    if (!o) {
        o = createSetObject();  /* 默认 intset 或空 dict */
        dbAdd(c->db, c->argv[1], o);
    }
    int added = 0;
    for (int j = 2; j < c->argc; j++)
        if (setTypeAdd(o, c->argv[j])) added++;
    addReplyLongLong(c, added);
}
```

### intset

```c
typedef struct {
    uint32_t encoding;  /* INT16 / INT32 / INT64 */
    uint32_t length;
    int8_t contents[];  /* 有序整数数组 */
} intset;
```

- **有序数组 + 二分查找**：O(log N) 查找，插入需 memmove O(N)
- 适合**小整数集合**；插入非整数或超阈值转 dict
- 升级 encoding（int16→int32→int64）当值域扩大

### dict Set

与 Hash 共用 dict 实现，仅使用 key，value 为 NULL 占位。O(1) 均摊增删查，内存高于 intset 但通用。

### 集合运算

| 命令 | 算法要点 |
|------|----------|
| `SINTER` | 小集合优先遍历，dict 或 intset |
| `SUNION` | 合并到临时 set |
| `SDIFF` | 基准 set 减 others |

`SINTERSTORE` 等将结果写入新 key，注意 `dirty` 与内存峰值。

## ZSet：score + member 双索引

Sorted Set 每个元素有 **member**（唯一）和 **score**（可重复，用于排序）。

### 双编码

| encoding | 条件 | 结构 |
|----------|------|------|
| `OBJ_ENCODING_LISTPACK` | 少元素、短 member | member/score 交替 |
| `OBJ_ENCODING_SKIPLIST` | 超阈值 | skiplist + dict |

```mermaid
flowchart LR
  DICT[dict: member → score]
  SKIP[skiplist: 按 score 排序]
  DICT -.->|同一 zset| SKIP
```

**dict**：O(1) 按 member 查 score（`ZSCORE`）  
**skiplist**：O(log N) 按 rank/score 范围（`ZRANGE`、`ZRANGEBYSCORE`）

### skiplist 结构

```c
typedef struct zskiplistNode {
    sds ele;
    double score;
    struct zskiplistNode *backward;
    struct zskiplistLevel level[];  /* 可变层 forward 指针 */
} zskiplistNode;
```

- 层数随机（p=0.25 升层），期望 O(log N)
- 同 score 按 member 字典序
- 从 header 沿 level 前进定位插入点

### ZADD

```c
void zaddCommand(client *c) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    if (!o) {
        o = createZsetObject();
        dbAdd(c->db, c->argv[1], o);
    }
    /* 解析 NX|XX|GT|LT|CH|INCR */
    int flag = /* ... */;
    double score = parseDoubleOrReply(c, c->argv[score_idx], NULL);
    int ret = zsetAdd(o, score, ele, &newscore, &flag);
    addReplyLongLong(c, ret);
}
```

`zsetAdd` 处理 listpack ↔ skiplist 转换、score 更新、`INCR` 模式。

### 范围查询

| 命令 | 索引方式 |
|------|----------|
| `ZRANGE` | rank 区间 |
| `ZRANGEBYSCORE` | score 区间 |
| `ZREVRANGE*` | 逆序 |
| `ZRANK` / `ZREVRANK` | member → rank |

`ZRANGE` 支持 BYSCORE、BYLEX、LIMIT、REV 等 Redis 6.2+ 统一语法。

### 聚合与存储

`ZUNIONSTORE` / `ZINTERSTORE` / `ZDIFFSTORE` 多 key 合并，权重与 AGGREGATE（SUM/MIN/MAX）。实现上迭代输入 zset，写入临时或目标 key。

## Stream：日志型数据结构

Stream 近似 append-only log，每条 entry 有 **ID**（`毫秒-序号`）和 **field-value 对**。

### 顶层结构

```mermaid
flowchart TD
  ST[stream] --> RAX[rax 树]
  RAX --> LP1[listpack of entries]
  RAX --> LP2[listpack ...]
  ST --> CG[consumer groups]
  CG --> PEL[pending entries list]
```

```c
typedef struct stream {
    rax *rax;               /* key=ID, val=listpack chunk */
    uint64_t length;
    streamID last_id;
    rax *cgroups;           /* group name → streamCG */
} stream;
```

- **rax**（压缩 radix tree）：按 ID 字典序索引 listpack 节点
- 每个 listpack 存多条 entry，控制单 node 大小
- ID 单调递增，`XADD` 可 `*` 自动生成

### XADD

```c
void xaddCommand(client *c) {
    /* 解析 MAXLEN ~| =, NOMKSTREAM, ... */
    streamID id;
    if (streamAppendItem(c->argv[1], &id, fields, ...)) {
        addReplyStreamID(c, &id);
    }
}
```

`MAXLEN ~ 1000` 近似 trimming，避免每条都精确删旧 entry 的开销。

### 读取：XREAD

- 非阻塞：按 ID 从 rax 定位，返回后续 entries
- 阻塞：`BLOCK ms` → `blockClient(c, BLOCKED_STREAM)`（第 12 篇）

### Consumer Groups

```mermaid
sequenceDiagram
  participant P as Producer
  participant S as Stream
  participant G as Group
  participant C as Consumer
  P->>S: XADD
  C->>S: XREADGROUP GROUP g c COUNT n STREAMS k >
  S->>C: entries + 进入 PEL
  C->>S: XACK id
  S->>G: 从 PEL 移除
```

| 概念 | 含义 |
|------|------|
| **Consumer Group** | 逻辑订阅方，组内竞争消费 |
| **PEL** | 已投递未 ACK 的 entry |
| **last-delivered-id** | 组消费进度 |

命令：`XGROUP CREATE`、`XREADGROUP`、`XACK`、`XPENDING`、`XCLAIM`（认领超时 pending）。

### rax 在 Redis 中的其他用途

- Stream ID 索引
- Cluster slot 映射
- 模块键索引

rax 做**路径压缩**的 radix tree，比标准 trie 省内存；单 child 链合并。

## 类型间选型（应用视角）

| 需求 | 推荐类型 |
|------|----------|
| 标签、去重 ID | Set |
| 排行榜、延迟队列 | ZSet |
| 事件溯源、消息队列 | Stream |
| 简单队列 | List（功能少于 Stream） |

## 内存与编码转换

```bash
OBJECT ENCODING myset    # intset 或 hashtable
OBJECT ENCODING myzset   # listpack 或 skiplist
MEMORY USAGE mystream
```

大 Stream trimming、`MAXLEN` 与 **del consumer group** 影响 rax 重构频率。ZSet skiplist 节点含 score + member + 多层指针，member 长时内存明显。

## 持久化注意

- RDB 序列化 intset/skiplist/rax 二进制格式
- 版本升级可能改变 encoding 阈值，RDB 加载后仍正确转换
- AOF 重写产生紧凑命令流

## 小结

- **Set**：小整数 intset，否则 dict；`SISMEMBER` O(1) 或 O(log N)
- **ZSet**：listpack 或 skiplist+dict 双索引；范围与 rank 查询 O(log N)
- **Stream**：rax 索引 listpack chunk；Consumer Group + PEL 支持 ACK 语义
- **rax / skiplist / intset** 是 Redis 经典内置结构，值得对照算法书阅读

下一篇：**MULTI/EXEC 事务**与 **BLPOP/XREAD BLOCK** 阻塞客户端机制。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [基础数据类型 String/List/Hash](/blog/redis-src-10-types-basic/) |
| 下一篇 | [事务 MULTI/EXEC 与阻塞客户端](/blog/redis-src-12-multi-blocked/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
