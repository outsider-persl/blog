---
title: "Redis 8.4 源码：过期键 expire、estore 与 ebuckets"
description: 被动过期 expireIfNeeded、主动过期 activeExpireCycle，及 8.x estore 时间桶 ebuckets 设计
slug: redis-src-09-expire
date: 2026-08-06
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - 过期
  - ebuckets
series:
  - Redis 8.4 源码阅读
series_order: 9
---

## 核心问题

`EXPIRE key 60` 之后，Redis 如何在 60 秒后删除 key？若从不访问该 key，它会不会永远占用内存？Redis 采用 **被动过期**（读时检查）+ **主动过期**（后台采样删除）双轨策略；8.x 引入 **estore + ebuckets**，用时间桶加速按时间范围扫描过期项。

## 过期语义概览

```mermaid
flowchart TD
  EX[EXPIRE / SET EX] --> ES[写入 expires / estore]
  GET[GET / 任意读] --> PI[expireIfNeeded 被动]
  CRON[serverCron / beforeSleep] --> AE[activeExpireCycle 主动]
  PI --> DEL[deleteExpiredKeyAndPropagate]
  AE --> DEL
  DEL --> AOF[AOF / 复制 DEL]
```

| 方式 | 触发点 | 特点 |
|------|--------|------|
| 被动过期 | `lookupKey` | 精确，仅访问时删除 |
| 主动过期 | cron / beforeSleep | 采样，防止冷 key 常驻 |
| 主从 | 复制流 | 从节点通常等主节点 DEL |

过期时间存**绝对毫秒时间戳**（非 TTL 倒计时），`TTL` 命令用 `expire_time - now` 计算剩余秒数。

## expires 字典与 estore

传统上每个 `redisDb` 有 `expires` kvstore：key → 过期时间戳。8.x 同时维护 **estore**（Expiration Store），内部用 **ebuckets** 按时间组织条目。

```c
typedef struct redisDb {
    kvstore *keys;
    kvstore *expires;       /* 兼容路径：key → when */
    estore *subexpires;     /* Hash field 过期 HFE */
} redisDb;
```

```c
struct _estore {
    EbucketsType *bucket_type;
    ebuckets *ebArray;          /* 每 slot 一个 ebuckets，或单桶 */
    int num_buckets_bits;
    unsigned long long count;
    fenwickTree *buckets_sizes;
};
```

**为何双结构**：`expires` kvstore 支持 O(1) 按 key 查 TTL；`estore` 支持按时间范围高效扫描，服务主动过期。

## 被动过期：expireIfNeeded

```c
int expireIfNeeded(redisDb *db, robj *key) {
    if (!keyIsExpired(db, key)) return 0;

    /* 从节点：不主动删，返回「逻辑不存在」 */
    if (server.masterhost) return 1;

    deleteExpiredKeyAndPropagate(db, key);
    return 1;
}
```

流程：

1. `keyIsExpired`：从 expires 取时间戳，与 `mstime()` 比较
2. 若过期且当前是 **master**：删除 key、expires 条目，传播 DEL
3. 若是 **slave**：不删物理 key，但 `lookupKey` 返回 NULL（读不到）

这保证主从 TTL 语义一致：从节点 slightly stale 可接受，最终以主为准。

### deleteExpiredKeyAndPropagate

- 从 `keys` / `expires` / estore 移除
- `server.dirty++`，AOF 追加 `DEL` 或内部过期标记
- 向 slave 发送 DEL
- 触发 keyspace 事件 `expired`

## 主动过期：activeExpireCycle

仅被动过期不够：冷 key 永不访问则永不删除。`activeExpireCycle` 在两种模式运行：

| 模式 | 调用点 | 时限 |
|------|--------|------|
| `ACTIVE_EXPIRE_CYCLE_FAST` | `beforeSleep` | ~2ms |
| `ACTIVE_EXPIRE_CYCLE_SLOW` | `serverCron` | 更激进，占 CPU 比例可调 |

### 采样策略（经典逻辑）

```mermaid
flowchart TD
  A[选 db] --> B[随机采样 expires]
  B --> C{已过期?}
  C -->|是| D[删除]
  C -->|否| E[跳过]
  D --> F{过期比例 > 25%?}
  E --> F
  F -->|是| B
  F -->|否| G[换 db 或结束]
```

- 每次从 expires 随机取若干 key
- 若过期比例 **高于 25%**，继续采样（说明大量 key 即将到期）
- 若低于 25%，暂停该 db，避免占用过多 CPU
- 8.x 可结合 **estore** 按 bucket 扫描「当前时间之前」的条目，减少无效采样

### 配置影响

| 配置 | 作用 |
|------|------|
| `active-expire-effort` | 1-10，主动过期 CPU 力度 |
| `hz` | cron 频率，影响 SLOW 模式调用次数 |

## estore：过期存储层

`estore.c` 封装对 ebuckets 数组的管理：

```c
estore *estoreCreate(EbucketsType *type, int num_buckets_bits);

void estoreAdd(estore *es, int eidx, void *item, long long expire_time);
void estoreRemove(estore *es, int eidx, void *item);
int estoreScanExpired(estore *es, long long now, ...);
```

- **单实例**：`num_buckets_bits = 0`，一个 ebuckets
- **Cluster**：与 slot 对齐，每 slot 独立桶数组
- **Fenwick tree**：快速找第一个非空 bucket，跳过空 slot

与 `kvstore` 类似，estore 的 `eidx` 与 key 的 hash slot 对应，主动过期可按 slot 轮转，避免单一大结构锁竞争（逻辑上仍单线程）。

## ebuckets：时间桶数据结构

`ebuckets.h` 头注释是最佳文档。核心思想：**按过期时间区间分桶**，扫描时只处理 `when <= now` 的 bucket。

### 四级层次

```mermaid
flowchart TD
  EB[ebuckets 顶层] --> B1[bucket 时间区间]
  EB --> B2[bucket ...]
  B1 --> S1[segment 链表 ≤16 项]
  S1 --> I1[item + ExpireMeta]
  S1 --> I2[item]
```

1. **ebuckets**：rax 树或小型链表（条目少时）
2. **bucket**：时间区间 `[low, high)`，rax key 为下界时间
3. **segment**：每桶内最多 `EB_SEG_MAX_ITEMS` 个 item 的循环单链表
4. **item**：嵌入 `ExpireMeta`（expire time + 链表指针）

### 为何用 segment 聚合

- rax 每 leaf 约 40 字节；segment 内每 item 仅多一个 next 指针
- 同 bucket 内增删 often 只改 segment，不必频繁改 rax 树
- 循环链表支持 O(1) 从 segment 中间删除

### Bucket 分裂与扩展

segment 满时尝试 **split bucket** 为更细时间区间；若所有 item TTL 完全相同则无法分裂，改用 **extended-segment** 链式挂载同 TTL 的大量 item。

```
插入前:  [ 11-76 ] -> Seg(16 items)
分裂后:  [ 11-36 ] -> Seg(9)
         [ 37-76 ] -> Seg(7)
```

### 主动过期如何利用 ebuckets

`ebucketsGetExpiredKey(eb, now)` 从 rax 取最小时间 key 的 bucket，若 `low <= now` 则遍历 segment 删除过期 item。比纯随机采样更**时间有序**，适合大量相近 TTL 的场景（如缓存雪崩前批量到期）。

## EXPIRE / TTL / PERSIST 命令

```c
void expireCommand(client *c) {
    /* 解析 EX / PX / EXAT / PXAT */
    /* setExpire(c->db, key, when) */
    /* estoreAdd / kvstore expires 同步更新 */
}

void ttlCommand(client *c) {
    long long expire = getExpire(c->db, key);
    if (expire < 0) addReplyLongLong(c, -2); /* 不存在 */
    else if (expire == 0) addReplyLongLong(c, -1); /* 无 TTL */
    else addReplyLongLong(c, (expire - mstime()) / 1000);
}
```

`PERSIST` 移除 expires 与 estore 条目，key 永不过期。

## Hash Field Expiration（HFE）

8.x 支持 **Hash 字段级过期**（`HEXPIRE` 等），使用 `db->subexpires` 与 hash 内嵌的 `ebuckets hfe`：

```c
ebuckets *hashTypeGetDictMetaHFE(dict *d);
```

field 过期与 key 过期并行：key 删除则 field 一并消失；field 过期只删 field 不删整个 hash（视命令语义）。

## 主从与 Cluster 注意点

| 场景 | 行为 |
|------|------|
| 主节点过期 | DEL 写入复制流 |
| 从节点读过期 key | `expireIfNeeded` 返回 NULL，不删 |
| Cluster | 每 slot 独立 expires/estore，过期扫描按 slot 推进 |
| RDB/AOF | expires 随 key 持久化；加载后 estore 重建 |

## 与淘汰策略 evict 的区别

| 机制 | 条件 | 目的 |
|------|------|------|
| **expire** | 设置了 TTL 且到期 | 语义删除 |
| **evict** | `maxmemory` 触顶 | 内存压力淘汰 |

两者都在 `lookupKey` 路径相交：先过期检查，再可能 evict。LRU/LFU 字段在 robj 上，与 expire 独立。

## 调试

```bash
# 观察 TTL
TTL mykey
PTTL mykey

# 强制触发（测试环境）
DEBUG SLEEP 0   # 配合调 hz
INFO stats      # expired_keys 计数
```

`INFO stats` 的 `expired_keys` 统计主动+被动删除次数。

## 小结

- **被动过期**：`lookupKey` → `expireIfNeeded`，读时删除，精确但不够
- **主动过期**：`activeExpireCycle` 采样或 estore 扫描，防止冷 key 泄漏
- **expires kvstore**：key → 绝对毫秒时间，O(1) TTL 查询
- **estore + ebuckets**：时间桶 + rax + segment，加速范围扫描、节省内存
- **主从**：从节点逻辑过期、物理删除跟主；复制 DEL 保持一致
- **HFE**：subexpires 支持 Hash field 级 TTL

下一篇进入**基础数据类型**：String、List、Hash 的 encoding 与命令实现。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [redisObject 与键空间](/blog/redis-src-08-keyspace/) |
| 下一篇 | [基础数据类型 String/List/Hash](/blog/redis-src-10-types-basic/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
