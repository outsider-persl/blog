---
title: "util 与 ae 事件循环"
description: Redis util.c 常用解析工具，以及 ae 库的文件事件、时间事件与 epoll/kqueue 多路复用
slug: redis-src-04-ae
date: 2026-08-01
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - ae
  - 事件循环
  - epoll
series:
  - Redis 8.4 源码阅读
series_order: 4
---

## 核心问题

Redis 如何在 **单线程** 里同时服务成千上万个连接？答案是 **非阻塞 socket + I/O 多路复用 + 事件循环**。`ae`（Antirez Events）库把 `epoll`/`kqueue`/`evport`/`select` 差异抽象掉，提供 **文件事件**（socket 读写）与 **时间事件**（cron、定时器）。

在此之前，`util.c` 里堆积了大量 **字符串解析、路径、匹配** 小工具——配置加载、协议解析、PSUBSCRIBE 模式匹配都依赖它们。本篇把 **util + ae** 放在一起：前者是「杂活工具箱」，后者是 **并发模型的心脏**。

源码：`src/util.c`、`src/ae.c`、`src/ae.h`，平台相关实现在 `ae_epoll.c`（Linux）、`ae_kqueue.c`（macOS/BSD）等。

---

## util.c：无处不在的小函数

### 数字与内存解析

Redis 配置和协议里大量 **字符串形式的数字**，需要安全转换：

```c
int string2ll(const char *s, size_t slen, long long *value);
int ll2string(char *s, size_t len, long long value);
long long memtoll(const char *p, int *err);  /* "2gb" → 字节数 */
```

`memtoll` 支撑 `maxmemory 2gb`、`CLIENT PAUSE` 等配置项：

```c
long long memtoll(const char *p, int *err) {
    char *end;
    long long val = strtoll(p, &end, 10);
    /* 根据 end 后缀 b/k/m/g/t 乘倍数 */
    return val;
}
```

**设计要点**：带长度版本的 `string2ll` 避免要求 `\0` 结尾，与 SDS /binary 数据友好；失败返回 0 而非 undefined behavior。

### 模式匹配

```c
int stringmatchlen(const char *pattern, int patternLen,
                   const char *string, int stringLen, int nocase);
```

用于 **PSUBSCRIBE** 的 glob 语义：`*`、`?`、`[abc]`。发布订阅路径上，每条消息可能要匹配多个 pattern，此函数调用频繁但实现紧凑。

### 其他常用

| 函数 | 用途 |
|------|------|
| `pathIsBaseName` / `getAbsolutePath` | RDB/AOF 路径、模块 so 路径 |
| `redisBuildId` | `INFO server` 的 build 标识 |
| `ld2string` | 浮点相关（部分命令） |
| `digits10` | 快速估算整数位数（格式化优化） |

util 没有复杂架构，**读 ae 和 config 时遇到陌生字符串转换，来 util 里搜函数名** 即可。

---

## ae 库概览

### 设计目标

```mermaid
flowchart TB
  subgraph ae [ae 事件循环]
    FE[File Events socket]
    TE[Time Events cron]
    BS[beforeSleep 钩子]
    FE --> Poll[aeApiPoll epoll/kqueue]
    TE --> Poll
    Poll --> CB[回调 rfileProc/wfileProc/timeProc]
    BS --> Poll
  end
```

- **单线程** 一次 `aeApiPoll` 返回多个就绪 fd
- **时间事件** 决定 poll 超时（最近定时器多久到期）
- **beforeSleep / afterSleep** 钩子插入「每轮循环开始前/后」的固定逻辑

### 核心结构（ae.h）

```c
#define AE_READABLE 1
#define AE_WRITABLE 2
#define AE_BARRIER  4   /* 与 WRITABLE 配合：先持久化再回复 */

typedef struct aeFileEvent {
    int mask;
    aeFileProc *rfileProc;  /* 可读回调 */
    aeFileProc *wfileProc;  /* 可写回调 */
    void *clientData;       /* 通常是 client* */
} aeFileEvent;

typedef struct aeEventLoop {
    int maxfd;
    int setsize;
    aeFileEvent *events;      /* 下标 = fd */
    aeFiredEvent *fired;
    aeTimeEvent *timeEventHead;
    int stop;
    void *apidata;            /* epoll fd 等 */
    aeBeforeSleepProc *beforesleep;
    aeBeforeSleepProc *aftersleep;
} aeEventLoop;
```

**fd 即下标**：`events[fd]` 直接索引，O(1) 取回调；`maxfd` 跟踪当前最大 fd 以优化某些实现。

---

## 文件事件 API

### 注册与删除

```c
int aeCreateFileEvent(aeEventLoop *el, int fd, int mask,
                      aeFileProc *proc, void *clientData);

void aeDeleteFileEvent(aeEventLoop *el, int fd, int mask);
```

典型注册链：

```c
/* 监听端口 */
aeCreateFileEvent(el, server.ipfd, AE_READABLE, acceptTcpHandler, NULL);

/* 新连接 */
aeCreateFileEvent(el, cfd, AE_READABLE, readQueryFromClient, c);

/* 待写回 */
aeCreateFileEvent(el, c->fd, AE_WRITABLE, writeToClient, c);
```

同一 fd 可同时监听 **READABLE | WRITABLE**，读写回调可以不同（`rfileProc` / `wfileProc`）。

### AE_BARRIER

特殊标志：**带 BARRIER 的可写事件** 会等 `beforesleep` 里持久化完成后再写 socket——保证 **回复客户端前 AOF/RDB 相关逻辑已处理**（复制场景也有类似顺序要求）。读 `handleClientsWithPendingWrites` 与 AOF 刷盘配合时可留意此标志。

---

## aeProcessEvents：一轮迭代

```c
int aeProcessEvents(aeEventLoop *el, int flags) {
    if (el->beforesleep) el->beforesleep(el);

    if (flags & AE_TIME_EVENTS)
        /* 计算到最近 time event 的 timeout */

    if (flags & AE_FILE_EVENTS) {
        numevents = aeApiPoll(el, tvp);  /* epoll_wait / kevent */

        for (j = 0; j < numevents; j++) {
            aeFileEvent *fe = &el->events[el->fired[j].fd];
            int mask = el->fired[j].mask;

            if (fe->mask & mask & AE_READABLE)
                fe->rfileProc(el, el->fired[j].fd, fe->clientData, mask);
            if (fe->mask & mask & AE_WRITABLE)
                fe->wfileProc(el, el->fired[j].fd, fe->clientData, mask);
        }
    }

    /* 处理到期的 time events */

    if (el->aftersleep) el->aftersleep(el);
    return processed;
}
```

```mermaid
sequenceDiagram
  participant Main as aeMain
  participant BS as beforeSleep
  participant Poll as aeApiPoll
  participant H as readQueryFromClient

  Main->>BS: 过期/AOF/写回
  Main->>Poll: 阻塞等待事件
  Poll->>H: fd 可读
  H->>H: processInputBuffer
  Main->>Main: time events
```

**关键**：回调里应 **快速返回**；长时间 CPU 会阻塞所有 client——Redis 命令处理就在 READABLE 回调链上。

---

## aeMain

```c
void aeMain(aeEventLoop *el) {
    el->stop = 0;
    while (!el->stop)
        aeProcessEvents(el, AE_ALL_EVENTS);
}
```

`aeStop` 用于优雅退出（`SHUTDOWN` 路径）。正常生产进程 **一辈子在 aeMain 里**。

---

## 时间事件

```c
long long aeCreateTimeEvent(aeEventLoop *el, long long milliseconds,
                            aeTimeProc *proc, void *clientData);
```

- 单向链表 `timeEventHead`，按 `when` 排序（近似）
- `timeProc` 返回下次间隔（ms），或 `AE_NOMORE` 一次性
- **`serverCron`**：默认每 100ms，处理过期采样、rehash 辅助、统计、复制 keepalive 等

文件事件与时间事件 **在同一线程交替执行**，不存在 libuv 那种「阶段」划分，模型更简单。

---

## 平台层：ae_epoll.c / ae_kqueue.c

编译时选择最优 backend（`config.h`）：

| 平台 | 默认 API |
|------|----------|
| Linux | epoll |
| macOS / BSD | kqueue |
| Solaris | evport |
|  fallback | select |

`aeApiPoll` 统一签名：把就绪 fd 填入 `el->fired[]`，返回数量。Redis **不暴露** epoll edge/level 给业务——细节封装在 ae 内。

macOS 本地开发读源码常看 `ae_kqueue.c`；生产 Linux 以 `ae_epoll.c` 为准。

---

## ae 与 Redis 子系统

| 回调 | 注册 fd | 作用 |
|------|---------|------|
| `acceptTcpHandler` | `server.ipfd` | 接受连接 |
| `readQueryFromClient` | client fd | 读请求 |
| `writeToClient` | client fd | 写回复 |
| `aeCreateTimeEvent(serverCron)` | — | 周期性维护 |

**beforeSleep**（在 `server.c`）每轮 poll 前运行：AOF 刷盘、快速过期、集群/阻塞客户端、**handleClientsWithPendingWrites**。所以完整路径是：

`beforeSleep → aeApiPoll → readQueryFromClient → ... → （下一轮 beforeSleep 写回）`

---

## 与 Node.js / Netty 对比

| | Redis ae | Node libuv | Netty |
|--|----------|------------|-------|
| 线程 | 单线程命令 | 单线程 JS + 线程池 | 多 EventLoop 线程 |
| 模型 | Reactor | 多阶段 loop | Reactor |
| 回调 | C 函数指针 | JS 回调 | ChannelHandler |

本站 [事件循环一文](/blog/event-loop/) 对比了 Node/Go/Tokio；Redis ae 更接近 **极简 Reactor**：无 microtask 队列，**beforeSleep 就是固定的「轮次开头钩子」**。

---

## 调试技巧

```bash
break aeProcessEvents
break readQueryFromClient
watch -location server.el->maxfd
```

观察一次 `redis-benchmark -c 100 -n 1000`：`maxfd` 上升、READABLE 回调频繁触发；若 WRITABLE 长期注册不删，可能有 **写缓冲积压** 或 **慢客户端**（`client-output-buffer-limit`）。

---

## 小结

**util.c** 提供字符串/内存/路径/模式匹配等 **基础工具**，本身无架构叙事，却是配置与协议层的润滑剂。

**ae** 是 Redis **单线程并发** 的核心：`aeCreateFileEvent` 注册 socket 回调，`aeCreateTimeEvent` 驱动 cron，`aeMain` 永不返回。理解 `aeProcessEvents` 一轮里 **beforeSleep → poll → 回调 → time events** 的顺序，就理解了命令何时被读、何时写回、何时做过期与 AOF。

下一篇回到 **server.c**：`main` 如何把 ae、dict、anet 组装成可运行的 Redis 进程。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [adlist 与 zmalloc](/blog/redis-src-03-adlist-zmalloc/) |
| 下一篇 | [服务器启动 main/initServer/beforeSleep](/blog/redis-src-05-startup/) |

**参考**

- Redis 源码 `src/ae.c`, `src/ae.h`, `src/ae_epoll.c`
- [redis-explain ae 注释](https://github.com/outsider-persl/redis-explain/blob/main/src/ae.c)
- [事件循环：Node.js 与主流模型对比](/blog/event-loop/)
