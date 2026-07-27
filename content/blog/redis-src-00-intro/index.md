---
title: "Redis 8.4 源码阅读导读与命令主链路"
description: Redis 8.4 源码阅读系列导读：全局架构、aeMain 到 call 的命令主链路，以及 19 篇连载计划
slug: redis-src-00-intro
date: 2026-07-28
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - 架构
  - 事件循环
series:
  - Redis 8.4 源码阅读
series_order: 0
---

## 核心问题

读 Redis 源码，从哪里下手？官方仓库 `src/` 下有 **100+ 个 C 文件**，涉及网络、持久化、集群、模块……如果一头扎进 `t_zset.c`，很容易迷失在细节里。

本系列的目标很明确：**按「基础设施 → 启动与 I/O → 命令与数据类型 → 持久化与复制 → 高级特性」的顺序**，把 Redis 8.4 的主干脉络串起来。本文作为 **第 0 篇导读**，回答两件事：

1. Redis 服务器在内存里大致长什么样？
2. 一条 `SET foo bar` 从 TCP 包到写回客户端，经过哪些函数？

配套精简注释源码见 [redis-explain](https://github.com/outsider-persl/redis-explain) 项目（`src/` 目录按阅读阶段标注 Phase 0–2），可与官方 [redis/redis](https://github.com/redis/redis) 对照阅读。

---

## 全局架构：单线程 + 事件驱动

Redis 的核心设计哲学是 **单线程执行命令**（8.x 起有 I/O 线程、后台 BIO 等辅助，但命令语义仍在主线程完成）。并发能力来自 **非阻塞 I/O + 事件循环**，而不是为每个连接开一个线程。

```mermaid
flowchart TB
  subgraph main [主线程]
    aeMain[aeMain 事件循环]
    cron[serverCron 定时任务]
    cmd[命令处理 call]
    aeMain --> cron
    aeMain --> cmd
  end
  subgraph storage [内存数据结构]
    dict[dict 键空间]
    robj[redisObject 值包装]
    sds[sds 字符串]
    dict --> robj --> sds
  end
  subgraph io [网络层]
    anet[anet socket]
    client[client 连接状态]
    anet --> client
  end
  client --> aeMain
  cmd --> dict
```

### 源码目录速览

| 区域 | 代表文件 | 职责 |
|------|----------|------|
| **基础库** | `sds.c`, `dict.c`, `adlist.c`, `zmalloc.c`, `util.c` | 字符串、哈希表、链表、内存统计 |
| **事件循环** | `ae.c`, `ae_epoll.c`, `ae_kqueue.c` | I/O 多路复用与定时器 |
| **服务器核心** | `server.c`, `server.h` | 启动、`server` 全局状态、命令调度 |
| **网络** | `anet.c`, `networking.c`, `connection.c` | 监听、读写、RESP 解析 |
| **命令** | `commands/*.json` → `commands.def`, `t_*.c` | 命令元数据与实现 |
| **持久化** | `rdb.c`, `aof.c` | RDB 快照、AOF 日志 |
| **复制/集群** | `replication.c`, `cluster.c` | 主从、分片 |

`server.h` 里的 `struct redisServer server` 是全局单例，几乎子系统都能在上面找到挂载点——读源码时建议常备此文件。

---

## 命令主链路：从 aeMain 到 call

理解 Redis，**命令主链路** 是最值得先刻进脑子的一条路径。下面以客户端发送 `*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n` 为例。

```mermaid
sequenceDiagram
  participant Client
  participant ae as aeMain
  participant accept as acceptTcpHandler
  participant read as readQueryFromClient
  participant parse as processInputBuffer
  participant proc as processCommand
  participant call as call
  participant handler as setCommand

  Client->>ae: TCP 连接到达
  ae->>accept: server.ipfd 可读
  accept->>read: createClient + 注册读事件
  Client->>read: 发送 RESP 命令
  ae->>read: client fd 可读
  read->>parse: 数据写入 querybuf
  parse->>proc: 解析 argv/argc
  proc->>call: 通过 ACL/事务等检查
  call->>handler: c->cmd->proc(c)
  handler-->>Client: addReply → 写回
```

### 1. aeMain：永不返回的主循环

`main()` 完成配置加载和 `initServer()` 后，调用 `aeMain(server.el)`，此后进程活在事件循环里：

```c
void aeMain(aeEventLoop *el) {
    el->stop = 0;
    while (!el->stop) {
        aeProcessEvents(el, AE_ALL_EVENTS);
    }
}
```

每一轮 `aeProcessEvents` 大致做：

1. 调用 `beforeSleep`（AOF 刷盘、过期清理、写回客户端等）
2. `aeApiPoll` 阻塞等待 I/O（Linux 上为 `epoll_wait`）
3. 触发文件事件回调（读/写 socket）
4. 处理到期的时间事件（`serverCron` 等）

### 2. acceptTcpHandler → createClient

`initServer()` 里通过 `anetTcpServer` 监听端口，并为 `server.ipfd` 注册 `acceptTcpHandler`：

```c
server.ipfd = anetTcpServer(server.neterr, server.port,
                            server.bindaddr, server.tcp_backlog);
aeCreateFileEvent(server.el, server.ipfd, AE_READABLE,
                  acceptTcpHandler, NULL);
```

新连接到来时：`anetTcpAccept` 得到 `cfd` → 设为非阻塞 + `TCP_NODELAY` → `createClient(cfd)` 分配 `client` 结构，注册 **可读回调 `readQueryFromClient`**。

### 3. readQueryFromClient → processInputBuffer

客户端发数据时，`readQueryFromClient` 从 socket 读到 `c->querybuf`（**SDS**），然后调用 `processInputBuffer`：

```c
void readQueryFromClient(connection *conn) {
    client *c = connGetPrivateData(conn);
    /* connRead 追加到 querybuf */
    nread = connRead(c->conn, ...);
    sdsIncrLen(c->querybuf, nread);
    processInputBuffer(c);
}
```

`processInputBuffer` 循环解析 RESP：

- 首字节 `*` → 多 bulk 数组（主流客户端协议）
- 否则 → inline 协议（如 `PING\r\n`）
- 解析完一条命令后调用 `processCommandAndResetClient`
- **Pipeline**：`querybuf` 里若还有数据，继续循环

### 4. processCommand：门卫

`processCommand` 是命令执行前的「总安检」：

| 步骤 | 说明 |
|------|------|
| `lookupCommand` | 在 `server.commands` 字典里查命令 |
| arity 检查 | 参数个数是否合法 |
| ACL | 用户是否有权执行、访问 key |
| 集群 | MOVED / ASK 重定向 |
| OOM | `maxmemory` 与 `CMD_DENYOOM` 标志 |
| 只读副本 | 从节点拒绝写命令 |
| MULTI | 事务中则 `queueMultiCommand` 入队 |

全部通过后，非事务场景进入 `call(c, CMD_CALL_FULL)`。

### 5. call：真正执行

```c
void call(client *c, int flags) {
    long long dirty = server.dirty;

    c->flags |= CLIENT_EXECUTING_COMMAND;
    c->cmd->proc(c);   /* ★ SET/GET/LPUSH... 的实现 */
    c->flags &= ~CLIENT_EXECUTING_COMMAND;

    /* 慢查询、commandstats 统计 */

    if (server.dirty > dirty)
        propagate(c->cmd, c->db, c->argv, c->argc, flags);
}
```

`c->cmd->proc` 指向具体命令函数（如 `setCommand`），通过 `addReply*` 族函数把结果写入客户端输出缓冲。实际发送到 socket 往往在 `beforeSleep` 里的 `handleClientsWithPendingWrites` 完成——这样可以把多次 `addReply` 合并写，减少系统调用。

---

## client 与 server：两个核心结构

### client：一条连接的上下文

每个 TCP 连接对应一个 `client`（`server.h`）：

| 字段 | 含义 |
|------|------|
| `querybuf` | 读缓冲（SDS），存放未解析的请求 |
| `argc` / `argv` | 当前命令参数 |
| `reply` / `buf` | 写回缓冲 |
| `db` | 当前逻辑库编号 |
| `flags` | 事务、阻塞、主从等状态位 |

### redisServer：进程级状态

`server` 结构体包含：事件循环 `el`、数据库数组 `db[]`、命令表 `commands`、连接监听 fd、持久化状态、复制/集群配置、统计计数……**读任何子系统前，先想它挂在 server 的哪个字段上**。

---

## 19 篇连载计划

本系列按阅读顺序共 **19 篇**（含本篇导读）：

| 序号 | 文章 | 核心文件 |
|------|------|----------|
| **0** | [导读与命令主链路](/blog/redis-src-00-intro/) | `server.c`, `networking.c` |
| **1** | [SDS 动态字符串](/blog/redis-src-01-sds/) | `sds.c`, `sds.h` |
| **2** | [dict 哈希表与渐进式 rehash](/blog/redis-src-02-dict/) | `dict.c`, `dict.h` |
| **3** | [adlist 与 zmalloc](/blog/redis-src-03-adlist-zmalloc/) | `adlist.c`, `zmalloc.c` |
| **4** | [util 与 ae 事件循环](/blog/redis-src-04-ae/) | `util.c`, `ae.c` |
| **5** | [服务器启动](/blog/redis-src-05-startup/) | `server.c` |
| **6** | [anet 与 config](/blog/redis-src-06-anet-config/) | `anet.c`, `config.c` |
| **7** | [客户端网络与 RESP](/blog/redis-src-07-networking/) | `networking.c`, `resp_parser.c` |
| **8** | [redisObject 与键空间](/blog/redis-src-08-keyspace/) | `object.c`, `db.c`, `kvstore.c` |
| **9** | [过期键管理](/blog/redis-src-09-expire/) | `expire.c`, `estore.c`, `ebuckets.c` |
| **10** | [基础类型 String/List/Hash](/blog/redis-src-10-types-basic/) | `t_string.c`, `t_list.c`, `t_hash.c` |
| **11** | [进阶类型 Set/ZSet/Stream](/blog/redis-src-11-types-advanced/) | `t_set.c`, `t_zset.c`, `t_stream.c` |
| **12** | [事务与阻塞客户端](/blog/redis-src-12-multi-blocked/) | `multi.c`, `blocked.c` |
| **13** | [Lua 脚本与 Functions](/blog/redis-src-13-script/) | `eval.c`, `functions.c` |
| **14** | [RDB/AOF 持久化](/blog/redis-src-14-persistence/) | `rdb.c`, `aof.c`, `rio.c` |
| **15** | [主从复制](/blog/redis-src-15-replication/) | `replication.c` |
| **16** | [Cluster/Sentinel/ACL](/blog/redis-src-16-cluster/) | `cluster.c`, `sentinel.c`, `acl.c` |
| **17** | [内存淘汰与 I/O 线程](/blog/redis-src-17-memory/) | `evict.c`, `iothread.c` |
| **18** | [模块系统](/blog/redis-src-18-module/) | `module.c`, `redismodule.h` |

建议阅读方式：

1. 本地 `make` 编译官方 Redis 8.4，配合 `redis-cli` 单步调试（`gdb attach` + 断点 `processCommand`）
2. 对照 [redis-explain](https://github.com/outsider-persl/redis-explain) 的 Phase 标注，先看精简版再读官方完整实现
3. 每篇末尾的「系列导航」按顺序跳转，避免跳跃造成上下文断裂

---

## 与「数据结构」文章的关系

本站已有 [Redis 数据结构](/blog/redis/) 一文，从 **KV 架构、SDS、redisObject、quicklist、listpack、跳表** 等角度讲解「数据在内存里怎么组织」。本系列 **源码阅读** 与之互补：

- 数据结构文：偏 **是什么、为什么这样设计**（面试与原理）
- 源码系列：偏 **代码在哪、调用链怎么走**（动手读 `src/`）

两篇可交叉参考；本系列第 7 篇起重会深入 `redisObject` 与各 `t_*.c`，与数据结构文形成闭环。

---

## 小结

Redis 8.4 的核心骨架并不复杂：**单线程事件循环** 驱动 **非阻塞网络 I/O**，读到的命令经 **RESP 解析 → processCommand 安检 → call 执行**，结果通过 **输出缓冲写回**。全局状态集中在 `server`，连接上下文在 `client`，键值数据在 `dict` + `redisObject`。

记住这条主链路后，再去读 SDS、dict、ae 等基础模块，就不会觉得它们是无根浮木——它们都服务于「高效地接命令、存数据、回回复」这一终极目标。

下一篇我们从最基础的 **SDS 动态字符串** 开始：Redis 里几乎 every key、every protocol buffer 都离不开它。

---

## 系列导航

| | |
|---|---|
| 上一篇 | （系列开篇） |
| 下一篇 | [SDS 动态字符串](/blog/redis-src-01-sds/) |

**参考**

- [Redis 源码仓库](https://github.com/redis/redis)
- [redis-explain 精简注释版](https://github.com/outsider-persl/redis-explain)
- [Redis 数据结构（本站）](/blog/redis/)
- [Redis 命令参考](https://redis.io/commands/)
