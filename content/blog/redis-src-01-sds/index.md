---
title: "SDS 动态字符串"
description: Redis SDS 五种 header 类型、内存布局、O(1) 长度与二进制安全，以及 append 扩容策略
slug: redis-src-01-sds
date: 2026-07-29
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - SDS
  - 数据结构
series:
  - Redis 8.4 源码阅读
series_order: 1
---

## 核心问题

C 语言字符串以 `\0` 结尾，`strlen` 是 O(n)，且无法表示含 `\0` 的二进制数据。Redis 需要 **频繁读长度、append、拼接** 的字符串——键名、值、`client->querybuf`、协议回复都依赖它。

**SDS（Simple Dynamic String）** 是 Redis 自研的动态字符串：`sds` 类型就是 `char *`，但指针前面藏着 header，实现 **O(1) 取长度**、**二进制安全**、**兼容 C 字符串 API**。

源码：`src/sds.h`、`src/sds.c`。精简注释版见 [redis-explain/src/sds.h](https://github.com/outsider-persl/redis-explain/blob/main/src/sds.h)。

---

## 设计目标 vs C 字符串

| 能力 | C 字符串 | SDS |
|------|----------|-----|
| 获取长度 | O(n) `strlen` | O(1) `sdslen` |
| 二进制安全 | 否（遇 `\0` 截断） | 是（靠 `len` 字段） |
| 缓冲区溢出 | 易（`strcat` 不检查） | `sdsMakeRoomFor` 预扩容 |
| 内存重分配 | 每次拼接可能 realloc | 预分配 + 惰性释放 |
| 与 libc 互操作 | 原生 | `buf` 仍 `\0` 结尾，可传 `printf` |

Redis 里 **所有 key 都是 SDS**，大量 value 内容、协议缓冲 likewise。读 `networking.c` 时看到 `c->querybuf` 是 `sds`，读 `db.c` 时 key 类型也是 `sds`——这是整个代码库的地基。

---

## 内存布局：指针指向 buf

SDS 的核心技巧：**用户持有的 `sds` 指针指向字符数组 `buf[]`，header 在 buf 前面**。

以 `sdshdr8` 为例（中等长度字符串）：

```
┌──────────┬───────┬───────┬───────┬─────────────┬───┐
│ sdshdr8  │ len   │ alloc │ flags │   buf[]     │\0 │
└──────────┴───────┴───────┴───────┴─────────────┴───┘
                              ↑
                         sds 指针指向这里
```

| header 字段 | 含义 |
|-------------|------|
| `len` | 已使用字节数（逻辑长度） |
| `alloc` | 已分配容量（不含 header 与 `\0`） |
| `flags` | 低 3 位存类型，供 `sdsType()` 识别 |
| `buf[]` | 柔性数组，实际数据 |

从 `sds` 回退到 header 的宏：

```c
typedef char *sds;

#define SDS_HDR(T,s) ((struct sdshdr##T *)((s)-(sizeof(struct sdshdr##T))))

static inline size_t sdslen(const sds s) {
    switch (sdsType(s)) {
        case SDS_TYPE_8:  return SDS_HDR(8,s)->len;
        case SDS_TYPE_16: return SDS_HDR(16,s)->len;
        /* ... */
    }
}
```

`flags` 字节紧挨 `buf[-1]`，所以 `sdsType(s)` 实现为 `s[-1] & SDS_TYPE_MASK`。

---

## 五种 header 类型

Redis 按字符串长度 **自动选择最省内存的 header**，避免短串背负 64 位长度字段：

| 类型 | 条件（约） | len/alloc 宽度 |
|------|------------|----------------|
| `TYPE_5` | 极短串 | 长度挤在 flags 高 5 位 |
| `TYPE_8` | `< 256` | uint8_t |
| `TYPE_16` | `< 64K` | uint16_t |
| `TYPE_32` | `< 4G` | uint32_t |
| `TYPE_64` | 更大 | uint64_t |

类型选择逻辑（`sdsReqType`）：

```c
char sdsReqType(size_t string_size) {
    if (string_size < 32)           return SDS_TYPE_5;
    if (string_size < 256)          return SDS_TYPE_8;
    if (string_size < 65536)        return SDS_TYPE_16;
    if (string_size < 4294967296ULL) return SDS_TYPE_32;
    return SDS_TYPE_64;
}
```

**细节**：空串不用 `TYPE_5`（`TYPE_5` 无 `alloc` 字段，无法 append），创建空串时会 **强制升级为 `TYPE_8`**：

```c
if (type == SDS_TYPE_5 && initlen == 0)
    type = SDS_TYPE_8;
```

这是读源码时容易忽略、但影响后续 `sdscat` 行为的一点。

---

## 创建与释放

### sdsnewlen：核心构造函数

```c
sds sdsnewlen(const void *init, size_t initlen) {
    char type = sdsReqType(initlen);
    if (type == SDS_TYPE_5 && initlen == 0)
        type = SDS_TYPE_8;

    int hdrlen = sdsHdrSize(type);
    void *sh = sds_malloc(hdrlen + initlen + 1);  /* +1 for \0 */

    if (!init)
        memset(sh, 0, hdrlen + initlen + 1);

    sds s = (char*)sh + hdrlen;
    /* 设置 header: len, alloc, flags */
    sdssetlen(s, initlen);
    sdssetalloc(s, initlen);

    if (initlen && init)
        memcpy(s, init, initlen);
    s[initlen] = '\0';
    return s;
}
```

常用包装：

```c
sds sdsnew(const char *init);   /* C 字符串 → SDS */
sds sdsempty(void);             /* 空串，可 append */
sds sdsdup(const sds s);        /* 深拷贝 */
void sdsfree(sds s);            /* 释放 */
```

### 释放路径

`sdsfree` 根据类型算出 `hdrlen`，一次性 `free(sh)` 释放 header + buf。**不要对 `sds` 指针直接 `free`**——那会漏掉 header，或造成 heap  corruption。

---

## 扩容策略：sdsMakeRoomFor

append 前调用 `sdsMakeRoomFor(s, addlen)`：

```mermaid
flowchart TD
  A[sdscatlen 请求追加 len 字节] --> B{sdsavail >= addlen?}
  B -->|是| C[直接 memcpy]
  B -->|否| D[计算 newlen = len + addlen]
  D --> E[新长度 < 1MB: newlen *= 2]
  D --> F[新长度 >= 1MB: newlen += 1MB]
  E --> G{当前 header 类型够用?}
  F --> G
  G -->|否| H[升级 header 类型并 realloc]
  G -->|是| I[原地 realloc]
  H --> C
  I --> C
```

策略要点：

1. **双倍扩容**（上限 `SDS_MAX_PREALLOC`），摊还 O(1) append
2. 超过 1MB 后改为 **线性增量**，避免大串过度浪费
3. 若 `len + addlen` 超出当前 header 表示范围，**升级** `TYPE_8 → TYPE_16 → ...`

`sdscatlen` 典型实现：

```c
sds sdscatlen(sds s, const void *t, size_t len) {
    s = sdsMakeRoomFor(s, len);
    if (s == NULL) return NULL;
    memcpy(s + sdslen(s), t, len);
    sdssetlen(s, sdslen(s) + len);
    s[sdslen(s)] = '\0';
    return s;
}
```

注意：`sdscat` 等函数可能 **返回与入参不同的指针**（realloc 搬家），调用方必须接收返回值：

```c
/* 错误 */
sdscat(s, "hello");
/* 正确 */
s = sdscat(s, "hello");
```

---

## 其他常用 API

| 函数 | 作用 |
|------|------|
| `sdscpylen` | 覆盖写入，可能缩短或扩容 |
| `sdsIncrLen` | 从 socket `read` 后直接增大 `len`（`readQueryFromClient` 用） |
| `sdsRemoveFreeSpace` | 释放尾部未用空间，省内存 |
| `sdscatfmt` | 格式化拼接（类似 sprintf） |
| `sdssplitlen` | 按分隔符拆成 `sds` 数组 |
| `sdsmapchars` | 字符替换 |

### sdsIncrLen 与网络读

`readQueryFromClient` 里常见模式：

```c
/* 先 MakeRoomFor 预留空间 */
c->querybuf = sdsMakeRoomFor(c->querybuf, readlen);
/* read 直接写入 buf 末尾 */
nread = connRead(c->conn, c->querybuf + sdslen(c->querybuf), readlen);
if (nread > 0)
    sdsIncrLen(c->querybuf, nread);
```

这样避免 `read → 临时 buffer → sdscat` 的额外拷贝。

---

## SDS 在 Redis 中的典型用途

```mermaid
flowchart LR
  SDS[sds]
  SDS --> K[键空间 dict key]
  SDS --> Q[client querybuf]
  SDS --> R[协议回复缓冲]
  SDS --> V[embstr 字符串值]
  SDS --> AOF[AOF 缓冲部分路径]
```

- **键**：`dictEntry->key` 类型为 `sds`
- **querybuf**：累积客户端请求，支持 pipeline 半包
- **embstr**：短字符串 value 与 `redisObject` 连续分配（后续篇章详述）
- **回复**：许多 `addReplySds` 路径直接构造 SDS 回复

理解 SDS 后，看到 `sdslen(c->querybuf)`、`c->qb_pos` 与 `sdslen` 配合做半包解析就不会陌生。

---

## 与 C 字符串混用注意事项

1. **只读场景**：`sds` 可当 `char*` 传给 `strcmp`、`printf("%s")`
2. **修改场景**：必须用 `sds*` API，禁止 `s[i]='x'` 后不自增 `len`
3. **二进制数据**：用 `sdslen` 定界，不要用 `strlen`
4. **线程安全**：SDS API 本身不保证并发；Redis 主线程模型下无争用

---

## 调试与实验建议

本地编译 Redis 后，可在 `tests/unit/type/string.tcl` 旁路写小实验，或在 `redis-cli` 用 `DEBUG SDS`（若版本提供）观察内部结构。GDB 断点：

```bash
break sdsnewlen
break sdsMakeRoomFor
run
```

观察一次 `SET` 命令中 key/value 各触发几次 SDS 分配。

---

## 小结

SDS 是 Redis 源码的 **第一块砖**：`char*` 外观 + 隐藏 header，兼顾 libc 兼容与动态字符串语义。五种 header 按长度分级，空串特殊处理以支持 append；`sdsMakeRoomFor` 双倍扩容 + 类型升级保证摊还性能。

读后续 `dict`（key 是 SDS）、`networking.c`（querybuf 是 SDS）、`t_string.c`（embstr/raw）都会反复遇到 SDS——本篇搞懂布局与 API 约定，后面能省不少查 typedef 的时间。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [导读与命令主链路](/blog/redis-src-00-intro/) |
| 下一篇 | [dict 哈希表与渐进式 rehash](/blog/redis-src-02-dict/) |

**参考**

- Redis 源码 `src/sds.h`, `src/sds.c`
- [redis-explain SDS 注释](https://github.com/outsider-persl/redis-explain/blob/main/src/sds.h)
- [Redis 数据结构 - SDS 章节](/blog/redis/)
