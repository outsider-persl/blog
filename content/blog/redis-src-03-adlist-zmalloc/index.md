---
title: "adlist 与 zmalloc"
description: Redis 通用双向链表 adlist 的设计与典型用途，以及 zmalloc 内存统计与 jemalloc 切换
slug: redis-src-03-adlist-zmalloc
date: 2026-07-31
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - adlist
  - zmalloc
  - 内存
series:
  - Redis 8.4 源码阅读
series_order: 3
---

## 核心问题

Redis 的键值数据在 `dict` 里，但 **进程内部还有大量「有序集合 of 指针」**：客户端链表、待写回队列、慢查询日志、阻塞客户端、模块回调链……这些不需要 O(1) 查找，需要 **顺序遍历、头尾插入、中间删除**。

**adlist** 提供泛型双向链表；**zmalloc** 则在 `malloc` 之上维护 **全局已用内存计数**，支撑 `INFO memory`、`maxmemory` 淘汰与 OOM 处理。二者都是「不起眼但无处不在」的基础设施。

源码：`src/adlist.c`、`src/adlist.h`、`src/zmalloc.c`。精简版见 [redis-explain](https://github.com/outsider-persl/redis-explain/tree/main/src)。

---

## adlist：通用双向链表

### 数据结构

```c
typedef struct listNode {
    struct listNode *prev;
    struct listNode *next;
    void *value;
} listNode;

typedef struct list {
    listNode *head;
    listNode *tail;
    void *(*dup)(void *ptr);
    void (*free)(void *ptr);
    int (*match)(void *ptr, void *key);
    unsigned long len;
} list;
```

```mermaid
flowchart LR
  head[head] --> n1[listNode value]
  n1 --> n2[listNode value]
  n2 --> n3[listNode value]
  n3 --> tail[tail]
  n3 -.-> n2
  n2 -.-> n1
```

与 SDS、dict 一样，adlist 通过 **回调** 实现泛型：

| 回调 | 用途 |
|------|------|
| `dup` | 复制 value（默认 NULL 表示不复制） |
| `free` | 释放 value |
| `match` | `listSearchKey` 时比较 |

### 常用 API

```c
list *listCreate(void);
void listRelease(list *list);
list *listAddNodeHead(list *list, void *value);
list *listAddNodeTail(list *list, void *value);
void listDelNode(list *list, listNode *node);
listNode *listSearchKey(list *list, void *key);

#define listLength(l) ((l)->len)
#define listFirst(l)  ((l)->head)
#define listLast(l)   ((l)->tail)
```

迭代器：

```c
typedef struct listIter {
    listNode *next;
    int direction;  /* AL_START_HEAD 或 AL_START_TAIL */
} listIter;

void listRewind(list *list, listIter *li);
listNode *listNext(listIter *li);
```

`listNext` 模式在 `handleClientsWithPendingWrites` 里很常见——遍历待写 client 逐个 `writeToClient`。

### 释放语义

- `listRelease`：若注册了 `free`，对每个 `value` 调用；然后释放所有 node 和 list 本身
- `listDelNode`：删单个节点，可选 `free(value)`
- **浅拷贝陷阱**：若 `free` 为 NULL，`listRelease` 不会释放 value 指向的对象——适合「链表不拥有元素」的场景

### 典型挂载点

| 链表 | 元素 | 文件 |
|------|------|------|
| `server.clients` | `client*` | `networking.c` |
| `server.clients_pending_write` | `client*` | `networking.c` |
| `server.clients_to_close` | `client*` | `networking.c` |
| `server.slaves` | `client*` | `replication.c` |
| `server.ready_keys` | 键事件 | `blocked.c` |
| 慢查询 | `slowlogEntry` | `slowlog.c` |

**为什么不用 dict？** 这些场景要 **FIFO 顺序** 或 **全量扫描**，链表 O(1) 头尾插入、O(n) 遍历足够，且实现简单、指针稳定（`listNode*` 可长期持有）。

### 与 quicklist 的区别

| | adlist | quicklist |
|--|--------|-----------|
| 用途 | 内核对象链表 | **List 数据类型** 的底层 |
| 元素 | `void*` 任意 | listpack 节点 |
| 文件 | `adlist.c` | `quicklist.c`, `t_list.c` |

勿混淆：用户 `LPUSH` 用的是 quicklist；`server.clients` 用的是 adlist。

---

## zmalloc：带统计的内存分配

### 为什么封装 malloc？

Redis 需要随时回答：**当前进程用了多少内存？** 用于：

1. `INFO memory` 的 `used_memory`
2. `maxmemory` 触发 **淘汰策略**（`evict.c`）
3. 复制缓冲区、客户端 querybuf 上限等 **配额检查**
4. 诊断内存异常与 OOM

直接调用 libc `malloc` 无法得到进程级「业务视角」的精确统计（尤其还要统一 jemalloc/tcmalloc 差异）。

### 核心思路

```c
static redisAtomic size_t used_memory = 0;

void *zmalloc(size_t size) {
    void *ptr = zmalloc_internal(size + PREFIX_SIZE);
    update_zmalloc_stat_alloc(size);
    return (char*)ptr + PREFIX_SIZE;
}

void zfree(void *ptr) {
    if (!ptr) return;
    void *realptr = (char*)ptr - PREFIX_SIZE;
    size_t size = PREFIX_SIZE ? zmalloc_size(realptr) : 0;
    update_zmalloc_stat_free(size);
    zfree_internal(realptr);
}
```

- 每次分配在 **用户指针前** 存实际 size（`PREFIX_SIZE`，通常 8 字节；jemalloc 路径可能直接用 `je_malloc_usable_size`）
- `used_memory` **原子累加/递减**
- 对外 API：`zmalloc`、`zcalloc`、`zrealloc`、`zfree`、`zstrdup`

### 常用 API

| 函数 | 说明 |
|------|------|
| `zmalloc_used_memory()` | 当前统计值 |
| `zmalloc_get_rss()` | 进程 RSS（OS 视角） |
| `zmalloc_set_oom_handler(fn)` | OOM 时回调（`main` 里注册 `redisOutOfMemoryHandler`） |
| `zmalloc_get_allocator_info()` | jemalloc stats 等 |

### 分配器选择

编译期决定底层实现（`Makefile` / `zmalloc.h`）：

| 环境 | 默认 | 切换 |
|------|------|------|
| Linux | **jemalloc** | `make MALLOC=libc` |
| macOS | **libc** | `make MALLOC=jemalloc` |
| 可选 | tcmalloc | `MALLOC=tcmalloc` |

jemalloc 优势：**减少碎片**、提供 `mallctl` 统计、对多线程分配更友好（Redis 主路径虽单线程，后台 BIO / 模块线程仍受益）。

```c
/*
 * 分配器选择 (编译时):
 *   Linux  默认 jemalloc
 *   macOS  默认 libc
 *   make MALLOC=libc / MALLOC=jemalloc 可切换
 */
```

### OOM 处理

`main()` 启动时：

```c
zmalloc_set_oom_handler(redisOutOfMemoryHandler);
```

分配失败时，handler 可记录日志、拒绝命令（`CMD_DENYOOM` 路径），而不是 silent crash。读 `processCommand` 里的 OOM 检查，最终都与 **zmalloc 统计 + maxmemory** 联动。

---

## adlist 与 zmalloc 协作示例

### createClient

```c
client *createClient(int fd) {
    client *c = zcalloc(sizeof(*c));  /* zmalloc 族 */
    c->querybuf = sdsempty();
    listAddNodeTail(server.clients, c); /* adlist */
    return c;
}
```

- `zcalloc`：分配 client 结构并计入 `used_memory`
- `listAddNodeTail`：挂到全局客户端链表，便于统计 `connected_clients`、断连清理

### handleClientsWithPendingWrites

```c
int handleClientsWithPendingWrites(void) {
    listIter li;
    listNode *ln;
    listRewind(server.clients_pending_write, &li);
    while ((ln = listNext(&li))) {
        client *c = listNodeValue(ln);
        writeToClient(c, 0);
    }
}
```

待写 client 存在 **adlist**；client 本身由 **zmalloc** 分配；写缓冲可能是 **SDS**——三条基础设施在此交汇。

---

## 内存统计与淘汰

```mermaid
flowchart TD
  Z[zmalloc used_memory]
  Z --> INFO[INFO memory]
  Z --> MAX{maxmemory > 0?}
  MAX -->|是| EVICT[evict 淘汰]
  MAX -->|否| OK[正常服务]
  EVICT --> Z
```

`freeMemoryIfNeeded`（`evict.c`）比较 `zmalloc_used_memory()` 与 `server.maxmemory`，按策略 LRU/LFU 等从 **键空间 dict** 删 key——删 key 会 `decrRefCount` 释放 redisObject，最终 `zfree` 下降统计。

注意：`used_memory` 是 **Redis 记账**；`used_memory_rss` 来自 OS，二者差值反映 **碎片与 allocator 行为**。

---

## 编码规范：为什么必须用 zmalloc

Redis 源码约定：**服务器路径禁止裸 `malloc/free`**（少数第三方或底层封装除外）。原因：

1. 统计一致
2. 便于切换 jemalloc
3. OOM 钩子统一
4. Sanitizer / 调试钩子可集中注入

读模块或 patch 时，若看到 `malloc` 应警惕是否绕过统计。

---

## 性能注意事项

**adlist**：

- `listSearchKey` 是 O(n)——只适合小规模或偶发查找
- 频繁中间插入/删除 O(1)，但 cache locality 不如数组
- 大量 client 时 `server.clients` 遍历在 `INFO CLIENT LIST` 等路径有成本

**zmalloc**：

- PREFIX 或 `malloc_usable_size` 有微小 overhead
- `zrealloc` 可能搬家，与 SDS 一样需 **接收新指针**
- jemalloc 大对象行为与 libc 不同，压测时要对齐生产 allocator

---

## 小结

**adlist** 是 Redis 内部的 **通用双向链表**，通过 dup/free/match 回调服务 client 列表、待写队列等；与 **quicklist**（List 类型底层）不同，别混用概念。

**zmalloc** 在分配器之上维护 **`used_memory`**，贯穿 OOM、淘汰、INFO 与运维决策；Linux 默认 jemalloc，理解其对碎片和 RSS 差异的解释很关键。

下一篇进入 **util 工具函数** 与 **ae 事件循环**——Redis 单线程并发的主引擎。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [dict 哈希表与渐进式 rehash](/blog/redis-src-02-dict/) |
| 下一篇 | [util 与 ae 事件循环](/blog/redis-src-04-ae/) |

**参考**

- Redis 源码 `src/adlist.c`, `src/zmalloc.c`
- [redis-explain adlist / zmalloc](https://github.com/outsider-persl/redis-explain/tree/main/src)
- [AGENTS.md - Allocator 说明](https://github.com/redis/redis/blob/unstable/AGENTS.md)
