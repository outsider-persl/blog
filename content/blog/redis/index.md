---
title: "Redis 数据结构"
description: 从全局 KV 架构、SDS、redisObject 到 quicklist、listpack、跳表等底层编码，覆盖 Redis 6/7 主流实现与面试常考的 ziplist 演进
slug: redis
date: 2026-02-28
draft: true
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 数据结构
  - 缓存
---

## 核心问题

学 Redis 数据结构，不能只记 `SET`/`HGET` 命令——真正决定性能与内存的是 **数据在内存里怎么组织**。一条命令的路径是：

**命令 → 查全局哈希表 → 取 key（SDS）→ 解包 value（redisObject）→ 按 encoding 访问具体底层结构**。

本文按 **架构 → 基础对象 → 复合编码 → 逻辑类型映射** 展开，以 **Redis 6 / 7**（当前生产最主流）为主；**ziplist** 等已废弃但面试仍常考的实现也会单独说明。

---

## 全局架构：KV 存在哪

Redis 实例在内存里维护多个 **逻辑数据库** `redisDb`（默认 16 个，`SELECT` 切换）。每个 `redisDb` 的核心是一个 **全局哈希表 `dict`**，所有 Key-Value 都挂在这张表上。

```mermaid
flowchart TB
  subgraph redisServer [Redis Server]
    db0[redisDb 0]
    db1[redisDb 1]
    dbN[redisDb ...]
  end
  db0 --> dict0[dict 哈希表]
  dict0 --> de1[dictEntry]
  dict0 --> de2[dictEntry]
  dict0 --> deN[dictEntry ...]
  de1 --> k1["key: SDS"]
  de1 --> v1["val: redisObject*"]
  v1 --> ptr1["ptr → 具体编码数据"]
```

### dictEntry：一条 KV 的「槽位」

哈希冲突用 **链地址法**。每个 `dictEntry` 大致包含：

| 字段 | 类型 | 含义 |
|------|------|------|
| `key` | `sds` | 用户 Key，**始终是 SDS** |
| `val` | `redisObject *` | 指向包装后的 Value |
| `next` | `dictEntry *` | 冲突链表下一节点 |

```c
// 概念结构，简化示意
typedef struct dictEntry {
    sds key;
    union {
        void *val;
        uint64_t u64;
        int64_t s64;
        double d;
    } v;
    struct dictEntry *next;
} dictEntry;
```

Redis 7 对部分 Value 做了 **键值嵌入优化**（Key 短时 Value 可直接塞进 `dictEntry` 的 union），但主线仍是：**Key = SDS，Value = redisObject 包装**。

### dict：两张表渐进式 rehash

`dict` 内部通常有 **两个哈希表** `ht[0]`、`ht[1]`。扩容时：

1. 新建更大的 `ht[1]`
2. 逐步把 `ht[0]` 的节点 **rehash** 到 `ht[1]`（渐进式，避免一次性阻塞）
3. 完成后 `ht[1]` 变 `ht[0]`

因此 Redis 能在 **Amortized O(1)** 下维持海量 Key，同时不把扩容尖刺全堆在一次命令上。

### 两层语义：type 与 encoding

用户看到的是 **逻辑类型**（String、Hash、List…），存在 `redisObject.type`；真正内存布局由 **编码** `redisObject.encoding` 决定，对命令层透明，随数据规模 **自动升降级**。

---

## SDS：Key 与 String Value 的基础

Redis **不使用 C 字符串** 存 Key 和 String 类型的 Value，而用自研的 **SDS（Simple Dynamic String）**。

### 为什么不用 C 字符串

| 问题 | C 字符串 | SDS |
|------|----------|-----|
| 取长度 | O(n) 扫描 `\0` | O(1)，header 存 `len` |
| 二进制安全 | `\0` 截断 | 按 `len` 读写，可存任意字节 |
| 缓冲区溢出 | 无 | 预分配 `alloc`，追加前检查 |
| 频繁拼接 | 每次 strlen + realloc | 惰性空间释放，减少 realloc |

### 结构演进（面试常问）

**Redis 3.2 之前**——固定 header + 柔性数组（`temp.md` / 老资料常见）：

```c
struct sdshdr {
    long len;    // 已用长度
    long free;   // 剩余可写空间
    char buf[];  // 数据 + 隐含 '\0'
};
```

**Redis 3.2+ 至今**——按字符串长度选用不同 header，**去掉 `free`，改用 `alloc` 记录总分配**，首字节 `flags` 标识 header 类型：

```c
struct __attribute__ ((__packed__)) sdshdr8 {
    uint8_t len;       // 已用
    uint8_t alloc;     // 总分配（不含 header）
    unsigned char flags;
    char buf[];
};
// 另有 sdshdr16 / sdshdr32 / sdshdr64，长字符串用更大字段
```

对外暴露的 `sds` 类型是指向 **`buf` 的指针**，而非 header 开头——通过 `buf[-1]` 的 `flags` 反查 header，API 侧像普通 `char *` 一样传递。

### String 的三种 encoding

String 逻辑类型在 `redisObject` 上还有 encoding 细分：

| encoding | 条件 | 说明 |
|----------|------|------|
| **INT** | 64 位可表示的整数 | `ptr` 直接存 `long long`，无 SDS 堆分配 |
| **EMBSTR** | 字符串 ≤ **44 字节**（Redis 7，随 `jemalloc` 对齐略有差异） | `redisObject` 与 SDS **同一块连续内存**，只读，改长则转 RAW |
| **RAW** | 更长字符串 | `redisObject` 与 SDS **分开分配**，可原地扩容 |

```
EMBSTR（一次 alloc）:
┌─────────────────────────────┐
│ redisObject │ sdshdr │ buf  │
└─────────────────────────────┘

RAW（两次 alloc）:
redisObject ──ptr──► sdshdr │ buf │...
```

**INT / EMBSTR** 是 Redis 省内存、提缓存命中率的典型手段——小整数、短缓存值在生产里占比极高。

---

## redisObject：Value 的统一包装

所有非嵌入优化的 Value 都通过 **`redisObject`（源码里常叫 `robj`）** 暴露给上层命令。

```c
typedef struct redisObject {
    unsigned type:4;        // 逻辑类型：STRING/LIST/HASH/SET/ZSET/STREAM...
    unsigned encoding:4;    // 底层编码：RAW/INT/QUICKLIST/LISTPACK...
    unsigned lru:LRU_BITS;  // LRU 时钟 或 LFU 计数（淘汰策略用）
    int refcount;           // 引用计数（共享对象、持久化等）
    void *ptr;              // 指向真实数据结构
} robj;
```

### type：用户看到的「是什么」

| type | 命令层表现 |
|------|------------|
| `STRING` | `GET` / `SET` / `INCR` |
| `LIST` | `LPUSH` / `LRANGE` |
| `HASH` | `HSET` / `HGET` |
| `SET` | `SADD` / `SISMEMBER` |
| `ZSET` | `ZADD` / `ZRANGE` |
| `STREAM` | `XADD` / `XREADGROUP` |

### encoding：内存里的「怎么存」

同一 `type` 可对应多种 `encoding`，由元素个数、长度、是否全整数等 **阈值配置**（`hash-max-listpack-*`、`set-max-intset-entries` 等）触发转换。

| type | 常见 encoding（Redis 7） |
|------|--------------------------|
| STRING | INT、EMBSTR、RAW |
| LIST | **QUICKLIST** |
| HASH | **LISTPACK**、HASHTABLE |
| SET | **INTSET**、LISTPACK、HASHTABLE |
| ZSET | **LISTPACK**、SKIPLIST+HASHTABLE |
| STREAM | **STREAM**（radix tree + listpack） |

### 编码转换

- **单向升级为主**：小数据紧凑编码 → 超阈值转 hashtable / skiplist / quicklist 节点分裂
- **降级**：删元素后 **多数情况下不会** 自动缩回紧凑编码（版本与类型有差异），面试常考
- **共享与 refcount**：整数 0–9999 等 **预分配共享对象**，`refcount` 特殊标记，节省小整数内存

---

## 版本脉络：生产主流 vs 面试旧题

| 版本 | 地位 | 关键结构变化 |
|------|------|--------------|
| **Redis 6.x** | 大量存量生产 | List 已是 quicklist；Hash/Set/ZSet 小数据用 **ziplist** |
| **Redis 7.x** | 当前新部署首选 | **listpack 全面替代 ziplist**（Hash/Set/ZSet/Stream 节点）；List 的 quicklist 节点内也改为 listpack |
| Redis 5 及更早 | 逐步退场 | List 可能还是 **linkedlist + ziplist** 双编码 |

**面试高频**：「Hash 底层 ziplist 和 hashtable 区别？」——答 **Redis 6 及之前** 用 ziplist；**Redis 7** 应答 **listpack + hashtable**，并说明 **ziplist 级联更新** 为何被废弃。

---

## 底层结构详解

### 1. dict / hashtable

**用途**：全局 Key 索引；Hash / Set 的 hashtable 编码；ZSet 的 member→score 映射。

```
         buckets[]
            │
    ┌───────┼───────┐
    ▼       ▼       ▼
  entry→entry   entry
  (链地址冲突)
```

- 均摊 O(1) 查找；负载因子超阈值触发 **渐进 rehash**
- Hash 的 hashtable 编码 = **两个 dict**：`field → value` + 域名字符串池

### 2. intset

**用途**：Set 元素 **全是整数** 且数量 ≤ `set-max-intset-entries`（默认 512）。

```
┌──────────────────────────────┐
│ encoding │ length │ contents[] │  ← 有序 int16/int32/int64 数组
└──────────────────────────────┘
```

- 内存极紧凑；查找 **二分 O(log N)**
- 插入非整数或超阈值 → 转 **hashtable**

### 3. skiplist（跳表）

**用途**：ZSet 在 **SKIPLIST** 编码下维护 **score 有序** 结构。

```
level 3:  head ──────────────────────► node D
level 2:  head ──────► node B ────────► node D
level 1:  head ──► A ──► B ──► C ──► D ──► NULL
          ↑ 同层指针 span 辅助排名；score 相同按 member 字典序
```

- 查找 / 插入 / 删除 **O(log N)**；**范围查询** 友好（ZRANGEBYSCORE）
- ZSet = **skiplist + dict** 各一份 member 指针，不是两份字符串

**为何不用红黑树**：实现更简单、范围遍历直观；Redis 作者实测跳表足够好——面试标准答案之一。

### 4. ziplist（Redis 7 已废弃，面试必知）

**历史用途（≤ Redis 6）**：Hash / Set / ZSet 元素少且短时；quicklist 的节点（≤ Redis 6）。

**结构**：一块 **连续内存**，表头 + 一串 entry + 表尾 `zlend`：

```
┌ zlbytes │ zltail │ zllen │ entry │ entry │ ... │ zlend ┘
```

每个 entry：`prevlen` + `encoding` + `data`（String 或整数）。

**优点**：极度紧凑，缓存友好。

**致命缺点——级联更新**：entry 变长时 `prevlen` 字段可能膨胀，触发 **后续 entry 连锁重写**；中间插入/删除成本不稳定。数据量大时 **O(n²)** 风险是它被抛弃的核心原因。

**Redis 7**：Hash/Set/ZSet/List 节点 **不再使用 ziplist**，统一换 **listpack**。

### 5. listpack（Redis 7+ 主流）

**用途**：替代 ziplist，作为 Hash/Set/ZSet 的小对象编码，以及 **quicklist 节点**、Stream 的消息 batch。

```
┌ total_bytes │ num_elements │ entry │ entry │ ... │ EOF ┘
```

每个 entry：**变长 header + 数据**，记录 **自身长度**，不再存「前一个 entry 有多长」。

| 对比 | ziplist | listpack |
|------|---------|----------|
| 前驱长度依赖 | 有 `prevlen`，易级联 | 无，只记自身 len |
| 中间插入/删除 | 不稳定 | 更可控 |
| 生产版本 | Redis ≤ 6 | **Redis 7+** |

**阈值（Redis 7 默认，可配置）**：

- Hash：`entry ≤ 128` 且 单 value `≤ 64B` → listpack
- ZSet：`entry ≤ 128` 且 member `≤ 64B` → listpack
- Set：小字符串集合 → listpack；全整数 → intset

### 6. quicklist（List 唯一 encoding，Redis 3.2+）

**用途**：List 逻辑类型的 **唯一** 底层（Redis 3.2 起 linkedlist 编码已移除）。

```
head ──► [ listpack 节点 ] ◄──► [ listpack ] ◄──► [ listpack ] ──► tail
         ↑ 双向链表                    ↑ 每节点是紧凑 listpack（Redis 7）
```

| 参数 | 含义 |
|------|------|
| `list-max-listpack-size` | 单节点 listpack 字节上限（默认 -2，约 8KB 量级） |
| `list-compress-depth` | 距头尾 N 层外的节点 **LZF 压缩** |

**设计动机**：纯链表指针开销大；纯 ziplist/listpack 大块数据更新贵——**链表 + 紧凑节点** 折中。头尾 `LPUSH`/`LPOP` O(1)，中间定位按索引 O(n) 遍历节点（Redis List 本就不擅长随机下标）。

**版本差异**：

- **Redis 6**：quicklist 节点内是 **ziplist**
- **Redis 7**：节点内改为 **listpack**

### 7. radix tree + listpack（Stream）

**用途**：Stream 类型专用；按消息 ID（`毫秒-序号`）范围检索。

```
radix tree（压缩前缀树）
  ├─ "1721548800" ──► listpack [ msg, msg, ... ]
  └─ "1721548900" ──► listpack [ msg, ... ]
```

- `XADD` 追加：找到或新建 listpack 节点，尾部写入 field-value
- 消费者组 PEL、ACK 在额外 **rax + dict** 结构维护
- 与 List 的区别：ID 单调、支持 **消费组** 与 **Pending** 语义

### 8. 基于 String 的「伪类型」

| 逻辑功能 | 底层 |
|----------|------|
| **Bitmap** | STRING + 位操作命令，扩展 SDS 长度 |
| **HyperLogLog** | STRING 外壳，内部 sparse/dense HLL 结构 |
| **GEO** | 实为 **ZSET**，Geohash 编码进 score |

---

## 逻辑类型：场景、命令与编码映射

理解架构后，选型看 **访问模式**；底层编码由 Redis 自动选择。

### String

**场景**：缓存 JSON、计数器、分布式锁、Bitmap 签到。

```text
SET cache:1001 "{...}" EX 3600
INCR stats:pv
SET lock:ord NX PX 30000
SETBIT sign:202607:uid:1 20 1
```

**编码路径**：整数 → INT；短串 → EMBSTR；长串 → RAW(SDS)。

### Hash

**场景**：对象字段、购物车；比 String JSON 更易 **单 field 更新**。

```text
HSET user:1001 name Alice age 28
HINCRBY cart:9001 sku:42 1
HSCAN user:1001 0 COUNT 100    # 大 Hash 勿 HGETALL
```

**编码路径**：小 Hash → **listpack**（Redis 7）；大 Hash → **hashtable**（两个 dict）。

### List

**场景**：轻量队列、Timeline；复杂 MQ 用 Stream。

```text
LPUSH queue:jobs "{job}"
BLPOP queue:jobs 30
LRANGE feed:1001 0 9
LTRIM feed:1001 0 999
```

**编码路径**：恒为 **quicklist**（节点 listpack / 旧版 ziplist）。

### Set

**场景**：标签、共同好友（`SINTER`）、去重、抽奖。

```text
SADD tags:42 Redis Cache
SINTER user:1:likes user:2:likes
SISMEMBER blacklist ip:1.2.3.4
```

**编码路径**：全整数且 ≤512 → **intset**；小字符串 → **listpack**；否则 **hashtable**。

### ZSet

**场景**：排行榜、延迟队列、权重优先。

```text
ZADD rank 9800 user:1001
ZREVRANGE rank 0 9 WITHSCORES
ZADD delay 1721548800 task:pay:1
```

**编码路径**：小集合 → **listpack**（按 score+member 排序紧凑存）；大集合 → **skiplist + dict**。

### Stream

**场景**：消费组、ACK、消息回溯。

```text
XADD orders * user 1001 amt 99.9
XGROUP CREATE orders cg1 $ MKSTREAM
XREADGROUP GROUP cg1 c1 COUNT 10 STREAMS orders >
XACK orders cg1 <id>
```

**编码路径**：**radix tree + listpack**。

---

## 全链路串讲：一条 HSET 怎样落地

```mermaid
sequenceDiagram
  participant Client
  participant Dict as 全局 dict
  participant Obj as redisObject
  participant LP as listpack / hashtable

  Client->>Dict: HSET user:1 name Alice
  Dict->>Dict: SDS key 哈希定位 dictEntry
  alt Key 不存在
    Dict->>Obj: 新建 OBJ_HASH, encoding=LISTPACK
  end
  Obj->>LP: 在 listpack 追加 field-value
  Note over LP: 超阈值则转 HASHTABLE 编码
```

1. **Key** `"user:1"` 存为 SDS，插入全局 `dict`
2. **Value** 新建 `redisObject`：`type=HASH`，`encoding=LISTPACK`，`ptr` 指向空 listpack
3. 每次 `HSET` 往 listpack 追加；field 数或 value 长度超阈值 → 分配 hashtable，**编码字段改写**，数据迁移
4. 之后 `HGET` 仍走同一套 API，**用户无感知**

---

## 生产与面试要点

| 主题 | Redis 7 答法 | 旧版 / 面试补充 |
|------|--------------|-----------------|
| 全局 KV | `dict` + `dictEntry`；key=SDS，val=redisObject | 渐进式 rehash |
| String | INT / EMBSTR / RAW(SDS) | SDS 3.2 前后 header 差异 |
| List | quicklist → listpack 节点 | Redis 6 节点是 ziplist；3.2 前 linkedlist |
| Hash 小对象 | listpack | **≤6：ziplist** |
| ZSet 有序 | skiplist + dict | 小数据 listpack；为何用跳表 |
| ziplist 缺点 | 已废弃 | **级联更新** |
| 单线程慢命令 | 大 Key 的 HGETALL、SMEMBERS、KEYS | 用 SCAN 系列 |

> 参考：[Redis Internals](https://redis.io/docs/latest/operate/oss_and_stack/reference/internals/) · [listpack 引入说明 Redis 7](https://raw.githubusercontent.com/redis/redis/7.0/00-RELEASENOTES)

---

## 小结

Redis 数据结构的学习路径可以固定为四层：

1. **全局 `dict`**：`dictEntry` 挂 SDS key 与 `redisObject` value
2. **基础对象**：SDS 管二进制安全字符串；`redisObject` 用 `type` + `encoding` + `ptr` 统一抽象
3. **复合编码**：quicklist、listpack、skiplist、intset、radix tree 等按场景拼装
4. **逻辑命令**：String / Hash / List / Set / ZSet / Stream 只是 API；底层随规模在紧凑结构与哈希/跳表之间 **自动切换**

**Redis 6 → 7 最大记忆点**：**listpack 取代 ziplist**；面试提到 ziplist 时，务必接上 **级联更新** 与 **listpack 如何规避**。生产排障则盯住 **编码阈值、单 Key 元素量、慢命令**——它们直接决定内存曲线与 P99 延迟。
