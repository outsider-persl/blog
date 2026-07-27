---
title: "dict 哈希表与渐进式 rehash"
description: Redis dict 链地址法、2 的幂桶大小、dictType 泛型回调，以及双表渐进式 rehash 机制
slug: redis-src-02-dict
date: 2026-07-30
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - dict
  - 哈希表
series:
  - Redis 8.4 源码阅读
series_order: 2
---

## 核心问题

Redis 的键值对存在哪？答案是每个逻辑库 `redisDb` 里的 **`dict`**。除此之外，命令表 `server.commands`、过期字典、集群槽映射、阻塞客户端集合……几乎 **所有「key → value」映射** 都复用同一套 `dict` 实现。

难点在于：Redis 是 **单线程** 服务，哈希表扩容若一次性迁移全部 bucket，会造成 **长时间阻塞**。`dict` 用 **两张表 + 渐进式 rehash** 把扩容成本摊到多次读写里——这是 Redis 面试与源码阅读的高频考点。

源码：`src/dict.h`、`src/dict.c`。可参考 [redis-explain/src/dict.h](https://github.com/outsider-persl/redis-explain/blob/main/src/dict.h)。

---

## 结构概览

```mermaid
flowchart TB
  subgraph dict [dict]
    type[dictType 回调]
    ht0[ht 0 主表]
    ht1[ht 1 rehash 表]
    idx[rehashidx 进度]
    type --> ht0
    type --> ht1
  end
  ht0 --> bucket0["table[i] → dictEntry 链表"]
  ht1 --> bucket1["table[j] → dictEntry 链表"]
```

### dictht：单张哈希表

```c
typedef struct dictht {
    dictEntry **table;      /* 桶数组 */
    unsigned long size;     /* 桶数量，始终 2^n */
    unsigned long sizemask; /* size - 1，位与取模 */
    unsigned long used;     /* 已有键数量 */
} dictht;
```

**桶数量永远是 2 的幂**，这样 `hash(key) & sizemask` 等价于 `hash % size`，位运算更快。

### dict：双表 + rehash 状态

```c
struct dict {
    dictType *type;
    dictht ht[2];        /* ht[0] 主表, ht[1] rehash 目标 */
    long rehashidx;      /* -1 = 未 rehash; 否则为当前迁移桶下标 */
    int16_t pauserehash; /* >0 时暂停 rehash（如 fork 子进程做 RDB） */
    /* ... */
};
```

### dictEntry：冲突链表节点

```c
typedef struct dictEntry {
    void *key;
    union {
        void *val;
        uint64_t u64;
        int64_t s64;
        double d;
    } v;
    struct dictEntry *next;
} dictEntry;
```

Redis 7+ 对部分场景有 **键值嵌入优化**（key 短时 value 可塞进 entry），主线仍是链地址法。查找冲突链时调用 `dictType.keyCompare`。

---

## dictType：泛型回调

同一份 `dict.c` 服务不同场景，靠 **`dictType`** 注入行为：

| 回调 | 作用 |
|------|------|
| `hashFunction` | 对 key 求哈希 |
| `keyCompare` | 判等 |
| `keyDup` / `valDup` | 插入时复制（可选） |
| `keyDestructor` / `valDestructor` | 删除时释放 |
| `no_value` | 纯集合，无 value 字段 |
| `resizeAllowed` | 是否允许扩容 |

示例：**键空间** 注册 `sds` 哈希 + 比较；**命令表** 用 SDS 存命令名，value 指向 `redisCommand` 结构。

```c
dict *d = dictCreate(&dbDictType);
dictAdd(d, key_sds, val_robj);
dictEntry *de = dictFind(d, key_sds);
```

这种设计让 `dict.c` 保持通用，业务差异全部外置到 `dictType`——读源码时 **看到 `dict*` 先找它的 `type`**。

---

## 查找：dictFind

```c
dictEntry *dictFind(dict *d, const void *key) {
    for (int table = 0; table <= 1; table++) {
        if (table == 0 || dictIsRehashing(d)) {
            dictht *ht = &d->ht[table];
            if (ht->used == 0) continue;

            uint64_t h = dictHashKey(d, key);
            unsigned long idx = h & ht->sizemask;
            dictEntry *de = ht->table[idx];
            while (de) {
                if (dictCompareKeys(d, key, de->key))
                    return de;
                de = de->next;
            }
        }
    }
    return NULL;
}
```

要点：

1. **正常情况** 只查 `ht[0]`
2. **rehash 期间** `ht[0]` 和 `ht[1]` 都可能命中，必须 **两表都查**
3. 冲突链长度取决于负载因子与哈希质量；`sds` 键使用 SipHash 防 HashDoS

---

## 插入与扩容

### dictAdd / dictReplace

插入前检查负载：若 `used / size` 超过阈值（且 `resizeAllowed`），调用 `dictExpand` 触发扩容。

```c
int dictAdd(dict *d, void *key, void *val) {
    if (dictIsRehashing(d))
        _dictRehashStep(d);  /* 写操作顺带迁移一步 */

    /* 分配 entry，头插到 ht[0].table[idx] 链表 */
    d->ht[0].used++;
    return DICT_OK;
}
```

- **新 key**：`dictAdd`
- **覆盖已有 key**：`dictReplace`（先删旧 value 再设新 value）

### rehash 期间新数据写哪？

**一律写入 `ht[0]`**（即使 `ht[0]` 某些桶已迁空）。已迁移的 key 只在 `ht[1]`；未迁移的仍在 `ht[0]`。查找时两表扫描保证正确性。

---

## 渐进式 rehash 详解

### 为什么需要渐进式？

假设键空间有 **百万级 key**，一次性 rehash 可能卡顿 **数十毫秒**——对延迟敏感的 Redis 不可接受。渐进式 rehash 把迁移拆成 **每次操作迁移若干 bucket**。

### 触发：dictExpand

```c
int dictExpand(dict *d, unsigned long size) {
    /* size 必须是 2 的幂，且 > ht[0].used */
    dictht n = { /* 分配新 table */ };

    d->ht[1] = n;
    d->rehashidx = 0;  /* 从 bucket 0 开始迁 */
    return DICT_OK;
}
```

### 迁移：dictRehash

```c
int dictRehash(dict *d, int n) {
    if (!dictIsRehashing(d)) return 0;

    while (n-- && d->ht[0].used > 0) {
        /* 跳过 ht[0] 空桶 */
        while (d->ht[0].table[d->rehashidx] == NULL)
            d->rehashidx++;

        /* 把该桶整条链表 re-link 到 ht[1] */
        dictEntry *de = d->ht[0].table[d->rehashidx];
        while (de) {
            dictEntry *next = de->next;
            unsigned long h = dictHashKey(d, de->key) & d->ht[1].sizemask;
            de->next = d->ht[1].table[h];
            d->ht[1].table[h] = de;
            d->ht[0].used--;
            d->ht[1].used++;
            de = next;
        }
        d->ht[0].table[d->rehashidx] = NULL;
        d->rehashidx++;
    }

    if (d->ht[0].used == 0) {
        /* 完成：ht[1] 晋升为 ht[0] */
        zfree(d->ht[0].table);
        d->ht[0] = d->ht[1];
        _dictReset(&d->ht[1]);
        d->rehashidx = -1;
    }
    return 1;
}
```

```mermaid
stateDiagram-v2
  [*] --> Normal: rehashidx = -1
  Normal --> Rehashing: dictExpand
  Rehashing --> Rehashing: dictRehash / 读写顺带迁移
  Rehashing --> Normal: ht[0].used == 0
```

### 谁在驱动迁移？

| 时机 | 行为 |
|------|------|
| **增删改查** | `_dictRehashStep`，通常迁移 1 个 bucket |
| **serverCron** | 空闲时 `dictRehashMilliseconds` 批量迁移 |
| **fork 前** | `pauserehash` 暂停，避免 COW 期间写过多 |

这保证了：**有负载时慢慢迁，空闲时加速迁，fork 时先停**。

---

## 缩容与删除

负载过低时可能 **缩容**（同样走双表 rehash，目标更小）。`dictDelete` 从链表摘除 entry，调用 destructor 释放 key/value。

过期键删除、 `DEL` 命令、`FLUSHDB` 都会大量操作 dict——理解 rehash 有助于解释 **偶发 latency spike**（恰好在 rehash 大表）。

---

## dict 在 Redis 中的挂载点

| dict 实例 | 键 | 值 | 文件 |
|-----------|----|----|------|
| `db->keys` | 用户 key (sds) | redisObject* | `db.c` |
| `db->expires` | key 指针 | expire time | `expire.c` |
| `server.commands` | 命令名 | redisCommand* | `server.c` |
| 模块/集群/阻塞 | 各异 | 各异 | 多处 |

读 `lookupKeyReadWithFlags` 最终会 `dictFind(db->keys, key)`；读 `lookupCommand` 会查 `server.commands`。

---

## 性能与设计权衡

**优点**：

- 实现成熟，泛型清晰
- 渐进式 rehash 平滑延迟
- 2 的幂桶 + 位与取模高效

**代价**：

- rehash 期间 **内存双倍**（两张表同时存在）
- 查找最坏 O(n)（冲突链；负载因子控制下期望 O(1)）
- 单线程迁移仍会在极端大表时占用 CPU 时间片

8.x 的 **kvstore**（多 DB 分片 dict）在极大规模 key 场景进一步优化锁与 rehash，但核心仍是 dict 语义——本篇的 rehash 模型依旧适用。

---

## 与 kvstore 的关系（8.x）

Redis 8 引入 `kvstore` 管理多个 `dict` 分片，改善大 keyspace 下的 rehash 与过期扫描。逻辑上仍是 **dict + 渐进式 rehash**；若读 `kvstore.c`，可把它视为 dict 的上层分片容器，本篇原理不需要推翻。

---

## 调试建议

GDB 观察 rehash：

```bash
break dictRehash
commands
  silent
  printf "rehashidx=%ld ht0_used=%lu ht1_used=%lu\n", d->rehashidx, d->ht[0].used, d->ht[1].used
  continue
end
```

对同一 DB 批量 `SET` 触发扩容，看 `rehashidx` 递增与 `ht[0].used` 下降。

---

## 小结

`dict` 是 Redis 的 **通用哈希表**：链地址法、`dictType` 泛型、双表渐进式 rehash。记住三句话：

1. 查找 rehash 期间查 **两表**
2. 写入 rehash 期间只写 **ht[0]**
3. 迁移由 **日常操作 + cron** 驱动，`pauserehash` 在 fork 等临界区暂停

搞懂 dict，读键空间、命令表、过期字典都是同一套剧本；下一篇看 **adlist 链表** 与 **zmalloc 内存统计**——它们支撑 client 列表、慢查询日志，以及 `INFO memory`。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [SDS 动态字符串](/blog/redis-src-01-sds/) |
| 下一篇 | [adlist 与 zmalloc](/blog/redis-src-03-adlist-zmalloc/) |

**参考**

- Redis 源码 `src/dict.h`, `src/dict.c`
- [redis-explain dict 注释](https://github.com/outsider-persl/redis-explain/blob/main/src/dict.h)
- [Redis 数据结构 - dict 章节](/blog/redis/)
