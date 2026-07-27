---
title: "Redis 8.4 源码：redisObject 与键空间 kvstore"
description: robj 类型编码、引用计数与 LRU/LFU，db.c 键空间操作及 Redis 8.x kvstore 分 slot 设计
slug: redis-src-08-keyspace
date: 2026-08-05
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - redisObject
  - kvstore
series:
  - Redis 8.4 源码阅读
series_order: 8
---

## 核心问题

Redis 把所有值都称为「对象」，所有命令都围绕 key 读写——**键空间**如何把 `SET foo bar` 里的 `bar` 存进去、又如何让 `GET foo` 高效取出来？答案是 **`redisObject`（robj）** 统一包装值，**`redisDb`** 用 **`kvstore`** 管理 key → robj 映射。

## 整体结构

```mermaid
flowchart TD
  CMD[命令 handler] --> LK[lookupKey / setKey]
  LK --> DB[(redisDb)]
  DB --> KS[kvstore keys]
  DB --> EX[kvstore expires]
  KS --> D0[dict slot 0]
  KS --> D1[dict slot 1]
  KS --> DN[dict slot N]
  D0 --> RO[robj]
  RO --> PTR[底层数据结构]
```

| 组件 | 文件 | 作用 |
|------|------|------|
| `redisObject` | `object.c` | 值的 type / encoding / ptr |
| 键空间 API | `db.c` | lookup、set、delete、scan |
| 分 slot 存储 | `kvstore.c` | 多 dict、集群友好 |
| 过期索引 | `kvstore` + `estore` | key → 过期时间（下篇详述） |

## redisObject：值的统一外壳

所有 String、List、Hash 等在逻辑上都是 `robj *`：

```c
typedef struct redisObject {
    unsigned type:4;        /* OBJ_STRING, OBJ_LIST, ... */
    unsigned encoding:4;    /* OBJ_ENCODING_RAW, INT, HT, ... */
    unsigned lru:24;        /* LRU 时钟 或 LFU 计数 */
    int refcount;
    void *ptr;              /* 指向实际数据 */
} robj;
```

### type 与 encoding 分离

**type** 是用户可见类型（`TYPE key` 命令返回）；**encoding** 是底层实现，可随数据规模自动转换。

以 String 为例：

| encoding | 条件 | ptr 含义 |
|----------|------|----------|
| `OBJ_ENCODING_INT` | 可表示为 long long | 整数直接存在 ptr |
| `OBJ_ENCODING_EMBSTR` | 长度 ≤ 44 字节 | robj + sdshdr8 一次分配 |
| `OBJ_ENCODING_RAW` | 更长字符串 | ptr → sds |

```c
robj *createStringObjectFromLongLong(long long value) {
    robj *o = createObject(OBJ_STRING, NULL);
    if (value >= 0 && value < OBJ_SHARED_INTEGERS) {
        o->encoding = OBJ_ENCODING_INT;
        o->ptr = (void*)(long)value;
    } else {
        o->encoding = OBJ_ENCODING_RAW;
        o->ptr = sdsfromlonglong(value);
    }
    return o;
}
```

共享整数对象 `shared.integers[0..9999]` 避免小整数重复分配。

### 引用计数

```c
void incrRefCount(robj *o) { o->refcount++; }

void decrRefCount(robj *o) {
    if (--o->refcount <= 0) {
        /* 按 type+encoding 释放 ptr */
        zfree(o);
    }
}
```

- 键空间 dict 持有 key 对应 val 的引用
- `c->argv`、回复缓冲、复制积压也可能临时 incr
- `UNLINK` 异步删除：先从 dict 移除，refcount 归零后交给 lazyfree 线程

### LRU / LFU

`o->lru` 字段复用：

- **volatile-lru / allkeys-lru**：存 LRU 时钟（分钟粒度）
- **LFU 策略**：高 16 位 decay，低 8 位 counter

`lookupKey` 在读/写路径更新该字段，供 `evict.c` 淘汰时使用。

### 编码转换

`tryObjectEncoding`、`trimStringObjectIfNeeded` 等会在合适时机压缩表示（如 RAW → INT）。`OBJECT ENCODING key` 可观察当前 encoding。

## redisDb：逻辑数据库

```c
typedef struct redisDb {
    kvstore *keys;              /* 键空间 */
    kvstore *expires;           /* 过期时间索引 */
    estore *subexpires;         /* Hash field 级过期（HFE） */
    dict *watched_keys;         /* WATCH 机制 */
    int id;
    /* ... */
} redisDb;
```

单机默认 16 个 `redisDb`（`SELECT 0-15`），每个 db 独立 keys / expires。

## db.c：键空间核心 API

### lookupKey：读路径入口

```c
robj *lookupKey(client *c, robj *key, int flags) {
    dictEntry *de = dbFind(c->db, key->ptr);
    if (!de) return NULL;

    robj *val = dictGetVal(de);

    if (expireIfNeeded(c->db, key)) return NULL;

    if (flags & LOOKUP_WRITE) {
        /* 更新 LRU/LFU */
    }
    return val;
}
```

| 函数 | 用途 |
|------|------|
| `lookupKeyRead` | 读命令，可能更新 LRU |
| `lookupKeyWrite` | 写命令 |
| `lookupKeyReadWithFlags` | 带 `LOOKUP_NOTOUCH` 等 |

**被动过期**：`expireIfNeeded` 在访问时发现 key 已过期则删除（下篇展开）。

### setKey：写路径

```c
void setKey(client *c, robj *key, robj *val, int flags) {
    dbSetValue(c->db, key, val, flags);
    signalModifiedKey(c, c->db, key);
    server.dirty++;
}
```

- 新 key → `dbAdd`；已存在 → 释放旧 val、更新 entry
- `server.dirty++` 标记需复制/AOF 持久化
- `signalModifiedKey` 触发 keyspace 通知、WATCH 标记

### dbDelete 与 UNLINK

```c
int dbDelete(client *c, redisDb *db, robj *key) {
    if (kvstoreDictDelete(db->keys, ...) == DICT_OK) {
        kvstoreDictDelete(db->expires, ...);
        server.dirty++;
        return 1;
    }
    return 0;
}
```

`UNLINK` 走 `dbAsyncDelete`：键立即从键空间消失，大对象内存由 bio/lazyfree 线程释放，避免阻塞主线程。

### SCAN 迭代

`SCAN` 命令通过 `kvstoreScan` 跨 slot 迭代，cursor 编码了 slot 索引与 dict 内 cursor，保证增量遍历不重复不漏（详见 `db.c` 中 `scanGeneric`）。

## kvstore：8.x 分 slot 键空间

Redis 8.x 将原先单个 `dict *keys` 演进为 **kvstore**：多个 dict 按 slot 分片。

```c
struct _kvstore {
    int flags;
    dictType dtype;
    dict **dicts;           /* 每个 slot 一个 dict */
    long long num_dicts;
    long long num_dicts_bits;
    list *rehashing;
    unsigned long long key_count;
    fenwickTree *dict_sizes; /* 各 slot 键数量前缀和，加速 SCAN */
    void *metadata[];
};
```

### 为何引入 kvstore

```mermaid
flowchart LR
  subgraph 收益
    A[集群 slot 映射自然]
    B[过期扫描按 slot 分批]
    C[降低单 dict rehash 停顿]
    D[支持 per-slot 元数据]
  end
```

| 场景 | 好处 |
|------|------|
| Cluster | slot = CRC16(key) mod 16384，与节点映射一致 |
| 主动过期 | 按 slot 采样，分散 CPU |
| rehash | 各 slot 独立 rehash，cron 渐进 resize |
| 内存统计 | keysizes histogram 等 per-dict 元数据 |

### slot 计算

```c
int keyHashSlot(char *key, int keylen) {
    return crc16(key, keylen) & 0x3FFF;  /* 16384 slots */
}
```

带 `{hash_tag}` 的 key 只对 tag 部分计算 slot，便于 Cluster 多 key 同节点。

### kvstore API 示例

```c
dictEntry *kvstoreDictFind(kvstore *kvs, int didx, sds key);
int kvstoreDictAdd(kvstore *kvs, int didx, void *key, void *val);
unsigned long long kvstoreScan(kvstore *kvs, unsigned long long cursor, ...);
```

`dbFind` / `dbAdd` 等是对 kvstore 的封装：先算 slot，再操作对应 dict。

### Fenwick Tree 与 SCAN

多 slot 时 cursor 高位编码 `didx`（dict 索引），低位是 dict 内游标。Fenwick tree 维护各 slot 键数量前缀和，**快速跳过空 slot**，让 `SCAN` 均摊更高效。

### 渐进 rehash

`kvstore` 维护 `rehashing` 链表与 `resize_cursor`，cron 任务分批 resize 各 slot dict，避免一次性 rehash 造成延迟尖刺。

## 命令实现模板

读命令：

```c
void getCommand(client *c) {
    robj *o = lookupKeyRead(c, c->argv[1]);
    if (!o) { addReplyNull(c); return; }
    addReplyBulk(c, o);
}
```

写命令：

```c
void setCommand(client *c) {
    setKey(c, c->argv[1], c->argv[2], 0);
    addReply(c, shared.ok);
}
```

复杂类型（List/Hash）在 `lookupKeyWrite` 拿到 robj 后，调用 `t_*.c` 中的 type-specific 函数操作 `o->ptr`。

## 键空间事件与 WATCH

- **Keyspace notifications**：`notifyKeyspaceEvent` 在 set/del/expire 时发布
- **WATCH**：`watchCommand` 把 client 注册到 `db->watched_keys`；`signalModifiedKey` 标记 `CLIENT_DIRTY_CAS`，`EXEC` 时失败

## 与持久化、复制的衔接

| 操作 | 影响 |
|------|------|
| `setKey` | `server.dirty++`，AOF 追加，复制流发送 |
| `dbDelete` | 同上，传播 DEL |
| `flushdb` | 清空 kvstore，异步或同步取决于实现路径 |

RDB 保存时遍历 `kvstore` 所有 slot 的 dict，序列化 key + robj。

## 内存观测

- `INFO memory`：总 key 数、各类型分布
- `MEMORY USAGE key`：`getObjectLength` 估算 robj + 底层结构
- `DBSIZE`：`kvstoreSize(db->keys)`

## 小结

- **robj**：type/encoding 分离，INT/EMBSTR/RAW 等编码节省内存；refcount 管理生命周期
- **redisDb**：keys + expires + subexpires；每个逻辑库独立
- **db.c**：lookupKey（含被动过期）、setKey、dbDelete 是所有命令的键空间入口
- **kvstore**：多分片 dict + Fenwick tree + 渐进 rehash，服务 Cluster 与扫描性能
- 命令 handler 模式：`lookupKey*` → 操作 `o->ptr` → `addReply*`

下一篇剖析**过期键**：被动/主动过期、`estore` 与 `ebuckets` 时间桶。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [客户端网络、RESP 解析与命令表](/blog/redis-src-07-networking/) |
| 下一篇 | [过期键管理](/blog/redis-src-09-expire/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
