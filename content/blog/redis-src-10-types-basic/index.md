---
title: "Redis 8.4 源码：基础类型 String、List、Hash"
description: t_string.c 整数编码，quicklist+listpack 的 List，Hash 的 listpack 与 dict 双编码
slug: redis-src-10-types-basic
date: 2026-08-07
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - String
  - List
  - Hash
series:
  - Redis 8.4 源码阅读
series_order: 10
---

## 核心问题

`SET`、`LPUSH`、`HSET` 看起来只是不同命令，底层却对应三种截然不同的内存布局。Redis 如何在**内存紧凑**与**操作复杂度**之间权衡？答案是 **type + encoding 双层模型**：对外统一 robj，对内按规模选择 INT/EMBSTR、quicklist、listpack 或 dict。

## 类型实现总览

```mermaid
flowchart LR
  subgraph String
    S1[INT]
    S2[EMBSTR]
    S3[RAW sds]
  end
  subgraph List
    L1[quicklist]
    L2[listpack 节点]
  end
  subgraph Hash
    H1[listpack]
    H2[dict HT]
  end
  CMD[命令] --> RO[robj]
  RO --> String
  RO --> List
  RO --> Hash
```

| 类型 | 源文件 | 底层结构 |
|------|--------|----------|
| String | `t_string.c` | sds / 整数 |
| List | `t_list.c`, `quicklist.c` | quicklist → listpack |
| Hash | `t_hash.c`, `listpack.c` | listpack 或 dict |

## String：最简单的命令模板

String 是其他类型的 building block（member、field 常是 string robj）。

### 编码选择

| encoding | 条件 | 内存特点 |
|----------|------|----------|
| `OBJ_ENCODING_INT` | 64 位可表示整数 | ptr 存值，零堆分配 |
| `OBJ_ENCODING_EMBSTR` | len ≤ 44 | robj+sdshdr 一次 alloc |
| `OBJ_ENCODING_RAW` | 更长 | ptr → sds，可修改 |

共享对象 `shared.ok`、`shared.czero` 等避免重复分配常用回复。

### SET / GET

```c
void setCommand(client *c) {
    robj *key = c->argv[1];
    robj *val = c->argv[2];
    /* 处理 NX|XX|GET|EX|PX|EXAT|PXAT|KEEPTTL */
    setKey(c, key, val, flags);
    addReply(c, shared.ok);
}

void getCommand(client *c) {
    robj *o = lookupKeyRead(c, c->argv[1]);
    if (!o) { addReplyNull(c); return; }
    addReplyBulk(c, o);
}
```

**读命令模板**：`lookupKeyRead` → 类型检查 → `addReply*`  
**写命令模板**：构造/修改 robj → `setKey` → `addReply*`

### INCR / DECR：原地整数

```c
void incrCommand(client *c) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    long long value;
    if (o) {
        if (getLongLongFromObject(o, &value) != C_OK) {
            addReplyError(c, "value is not an integer");
            return;
        }
        value++;
    } else {
        value = 1;
    }
    setKey(c, c->argv[1], createStringObjectFromLongLong(value), 0);
    addReplyLongLong(c, value);
}
```

若原 string 非 INT encoding，需解析 sds；成功后写回 INT 或 sds。单线程保证 **INCR 原子性**（无竞态）。

### 其他 String 命令

| 命令 | 要点 |
|------|------|
| `APPEND` | RAW sds 追加，可能触发 encoding 转换 |
| `STRLEN` | INT 转十进制长度 |
| `GETRANGE` / `SETRANGE` | 字节索引，非 Unicode 感知 |
| `MSET` / `MGET` | 循环 setKey / lookupKeyRead |
| `SETEX` | SET + EXPIRE 组合 |

## List：quicklist + listpack

List 是有序、可重复元素序列。Redis 3.2+ 用 **quicklist**（双向链表 of listpack），替代旧 ziplist 链表。

### 结构

```mermaid
flowchart LR
  QL[quicklist] --> N1[quicklistNode]
  N1 --> LP1[listpack]
  N1 --> N2[quicklistNode]
  N2 --> LP2[listpack]
```

```c
/* quicklistNode */
typedef struct quicklistNode {
    struct quicklistNode *prev, *next;
    unsigned char *lp;      /* listpack 二进制 blob */
    unsigned int sz;
    unsigned int count;     /* entry 数量 */
    int encoding;           /* RAW / LZF 压缩 */
} quicklistNode;
```

- 小 list：单节点 listpack，内存连续
- 大 list：多节点，每节点 listpack 控制在 `list-max-listpack-size` 以内
- 可选 **LZF 压缩**节点（`list-compress-depth`）

### listpack 格式

listpack 是紧凑序列：`[entry][entry]...`，每个 entry 带 length 前缀。相比 ziplist **无级联更新**，插入删除更稳定。

### LPUSH / RPOP

```c
void lpushCommand(client *c) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    if checkType(c, o, OBJ_LIST) { return; }
    if (!o) {
        o = createQuicklistObject();
        dbAdd(c->db, c->argv[1], o);
    }
    for (int j = c->argc - 1; j >= 1; j--)
        quicklistPushHead(o->ptr, c->argv[j]);
    addReplyLongLong(c, quicklistCount(o->ptr));
}
```

`createQuicklistObject` 设置 `type=OBJ_LIST`, `encoding=OBJ_ENCODING_QUICKLIST`, `ptr=quicklist*`。

### 常用 List 命令

| 命令 | 复杂度 | 说明 |
|------|--------|------|
| `LPUSH` / `RPUSH` | O(1) 均摊 | 头尾插入 |
| `LPOP` / `RPOP` | O(1) | 空 list 删 key |
| `LRANGE` | O(S+N) | 定位起点 + 遍历 N 个 |
| `LTRIM` | O(N) | 保留区间 |
| `LINSERT` | O(N) | 按 pivot 查找 |
| `BLPOP` | 阻塞 | 见第 12 篇 blocked.c |

`LINDEX`、`LLEN` 等在 quicklist 上按 index 定位，可能跨节点。

## Hash：field-value 映射

Hash 适合存储对象属性：`user:1` → `{name, age, ...}`。

### 双编码

| encoding | 条件 | 结构 |
|----------|------|------|
| `OBJ_ENCODING_LISTPACK` | field 少、值短 | 交替 field/value |
| `OBJ_ENCODING_HT` | 超阈值 | dict(field → value) |

阈值由 `hash-max-listpack-entries`、`hash-max-listpack-value` 控制。

```mermaid
flowchart TD
  HSET[HSET] --> CHECK{超阈值?}
  CHECK -->|否| LP[listpack 追加]
  CHECK -->|是| CONV[转 dict HT]
  CONV --> DICT[dict 插入]
```

### HSET / HGET

```c
void hsetCommand(client *c) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    if (!o) {
        o = createHashObject();
        dbAdd(c->db, c->argv[1], o);
    }
    int updated = hashTypeSet(o, c->argv[2], c->argv[3], flags);
    addReplyLongLong(c, updated);
}

void hgetCommand(client *c) {
    robj *o = lookupKeyRead(c, c->argv[1]);
    if (!o) { addReplyNull(c); return; }
    robj *v = hashTypeGet(o, c->argv[2]);
    if (!v) addReplyNull(c);
    else addReplyBulk(c, v);
}
```

`hashTypeSet` 内部处理 listpack ↔ dict 转换、`HSETNX`、field 级过期（HFE）等。

### 其他 Hash 命令

| 命令 | 说明 |
|------|------|
| `HMSET` / `HMGET` | 批量 field |
| `HGETALL` | 扫描全部 field-value |
| `HDEL` | 删 field，空 hash 删 key |
| `HINCRBY` | 整数 field 自增 |
| `HSCAN` | 增量迭代 field |
| `HEXPIRE` | field 级 TTL（8.x） |

### listpack Hash 布局

```
[field1][value1][field2][value2]...
```

field 与 value 紧挨，cache 友好；field 过多或 value 过长时转 dict，O(1) 单 field 访问。

## 类型检查与错误处理

```c
int checkType(client *c, robj *o, int type) {
    if (o && o->type != type) {
        addReplyError(c, "WRONGTYPE Operation against a key holding the wrong kind of value");
        return 1;
    }
    return 0;
}
```

所有 `t_*.c` 命令入口先 `lookupKey*`，再 `checkType`。

## 编码观察与调试

```bash
OBJECT ENCODING mykey
TYPE mykey
MEMORY USAGE mykey
```

| 命令 | 示例输出 |
|------|----------|
| String INT | `int` |
| String 短 | `embstr` |
| List | `quicklist` |
| Hash 小 | `listpack` |
| Hash 大 | `hashtable` |

## 与键空间、持久化的关系

- 修改 list/hash 内部结构不更换 key 的 robj 指针时，仍 `signalModifiedKey` + `dirty++`
- RDB 序列化 type + encoding + 底层 blob
- 模块 `RedisModule_OpenKey` 可读写原生 type

## 设计启示

1. **渐进式 encoding**：小数据紧凑，大数据可扩展结构
2. **命令薄、type 函数厚**：`t_string.c` 解析参数，核心在 `object.c` / `quicklist.c` / `hashType*`
3. **单线程原子**：INCR、LPUSH 无需锁
4. **内存上限联动**：大 value 影响 evict、lazyfree、`UNLINK`

## 小结

- **String**：INT/EMBSTR/RAW；SET/GET 是键空间 + 回复的标准范式
- **List**：quicklist 链 listpack；头尾 O(1)，中间定位 O(N)
- **Hash**：小 listpack、大 dict；自动转换对应用透明
- 实现新命令：复用 `lookupKey*` / `setKey` / `checkType` / `addReply*`

下一篇覆盖 **Set、ZSet、Stream** 及 intset、skiplist、rax 等高级结构。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [过期键管理](/blog/redis-src-09-expire/) |
| 下一篇 | [进阶数据类型 Set/ZSet/Stream](/blog/redis-src-11-types-advanced/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
