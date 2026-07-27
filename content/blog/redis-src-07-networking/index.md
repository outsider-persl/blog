---
title: "Redis 8.4 源码：客户端网络、RESP 解析与命令表"
description: 从 readQueryFromClient 到 processInputBuffer，梳理 RESP 协议解析、pendingCommands 流水线与 commands 注册查找
slug: redis-src-07-networking
date: 2026-08-04
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - 网络
  - RESP
series:
  - Redis 8.4 源码阅读
series_order: 7
---

## 核心问题

客户端发来 `*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n` 之后，Redis 如何把字节流变成可执行的 `SET foo bar`？**网络层**负责读 socket、**RESP 解析器**负责拆包、**命令表**负责把 `argv[0]` 映射到 `setCommand` 函数指针——三者串联构成请求主链路。

## 请求主链路概览

```mermaid
flowchart TD
  A[acceptTcpHandler] --> B[createClient]
  B --> C[aeCreateFileEvent READABLE]
  C --> D[readQueryFromClient]
  D --> E[processInputBuffer]
  E --> F{reqtype?}
  F -->|* 开头| G[processMultibulkBuffer]
  F -->|其他| H[processInlineBuffer]
  G --> I[pendingCommands 队列]
  H --> I
  I --> J[processCommandAndResetClient]
  J --> K[processCommand → call]
  K --> L[addReply* → writeToClient]
```

| 阶段 | 文件 | 职责 |
|------|------|------|
| 连接建立 | `networking.c` | accept、非阻塞、TCP_NODELAY |
| 读事件 | `networking.c` | `readQueryFromClient` 追加 `querybuf` |
| 协议解析 | `resp_parser.c` / `networking.c` | inline / multibulk |
| 命令分发 | `commands.c` | `lookupCommand` → handler |
| 写回 | `networking.c` | `addReply*`、`handleClientsWithPendingWrites` |

## readQueryFromClient：从 socket 到 querybuf

`readQueryFromClient` 是 `AE_READABLE` 事件的回调。8.4 中客户端通过 `connection` 抽象层读写，支持主线程与 I/O 线程。

核心逻辑：

1. 根据当前解析状态决定 `readlen`（普通 16KB，大参数 `BIG_ARG` 则精确读满一个 bulk）
2. 从 socket 读到 `c->querybuf`（sds 动态字符串）
3. 调用 `processInputBuffer(c)` 尝试消费已完整到达的命令

```c
void readQueryFromClient(connection *conn) {
    client *c = connGetPrivateData(conn);
    readlen = PROTO_IOBUF_LEN;

    /* 大 bulk 参数：尽量让 querybuf 恰好容纳一个 SDS，避免二次拷贝 */
    if (c->reqtype == PROTO_REQ_MULTIBULK && c->bulklen >= PROTO_MBULK_BIG_ARG) {
        ssize_t remaining = (c->bulklen + 2) - (sdslen(c->querybuf) - c->qb_pos);
        if (remaining > 0) readlen = remaining;
    }

    nread = connRead(c->conn, c->querybuf + qblen, readlen);
    sdsIncrLen(c->querybuf, nread);

    if (processInputBuffer(c) == C_ERR)
        freeClientAsync(c);
}
```

**优化细节**：

- **可复用 query buffer**：小请求可共享 `thread_reusable_qb`，减少分配
- **非贪婪扩容**：初始读避免 sds 过度预分配，与 `RESIZE_THRESHOLD` 机制配合
- **I/O 线程**：读可在 I/O 线程完成，解析与执行回到主线程

## RESP 协议：客户端发来的命令格式

RESP（REdis Serialization Protocol）是 Redis 的线协议。客户端命令几乎总是 **Array of Bulk Strings**：

```
*3\r\n          ← argc = 3
$3\r\nSET\r\n   ← argv[0]
$3\r\nfoo\r\n   ← argv[1]
$3\r\nbar\r\n   ← argv[2]
```

| 前缀 | 类型 | 示例 |
|------|------|------|
| `+` | Simple String | `+OK\r\n` |
| `-` | Error | `-ERR unknown\r\n` |
| `:` | Integer | `:1000\r\n` |
| `$` | Bulk String | `$6\r\nfoobar\r\n` |
| `*` | Array | `*2\r\n...` |

RESP3 扩展了 `_` null、`,` double、`~` set、`>` push 等类型，用于服务端回复；**客户端命令仍以 RESP2 multibulk 为主**。

### Inline 模式（兼容 telnet）

旧式单行命令仍被支持：

```
PING\r\n
GET foo\r\n
```

首字节不是 `*` 时，`reqtype = PROTO_REQ_INLINE`，按空格分割到 `\r\n`。

## processInputBuffer：解析 + 流水线

8.4 的 `processInputBuffer` 比早期版本复杂：引入 **pendingCommands** 队列，支持 **lookahead 预解析**（默认多条命令提前 parse，再逐条 execute）。

```mermaid
flowchart LR
  subgraph parse
    QB[querybuf] --> PC[pendingCommands]
  end
  subgraph exec
    PC --> CMD[processCommandAndResetClient]
    CMD --> QB
  end
```

主循环条件：

```c
while ((c->querybuf && c->qb_pos < sdslen(c->querybuf)) ||
       c->pending_cmds.ready_len > 0)
{
    if (c->flags & CLIENT_BLOCKED) break;
    if (c->flags & CLIENT_PENDING_COMMAND) break;

    /* 解析阶段：最多 lookahead 条命令 */
    while (parse_more && c->pending_cmds.ready_len < lookahead) {
        if (!c->reqtype) {
            c->reqtype = (c->querybuf[c->qb_pos] == '*')
                ? PROTO_REQ_MULTIBULK : PROTO_REQ_INLINE;
        }
        /* processInlineBuffer / processMultibulkBuffer */
        addPendingCommand(&c->pending_cmds, pcmd);
        preprocessCommand(c, pcmd);
    }

    /* 执行阶段：从 pending 队列取 head */
    processCommandAndResetClient(c);
}
```

**关键守卫**：

| 条件 | 行为 |
|------|------|
| `CLIENT_BLOCKED` | 停止解析（BLPOP 等阻塞命令） |
| `CLIENT_PENDING_COMMAND` | 已有 argv 待执行，不再 parse |
| `CLIENT_MASTER` + busy script | 只累积复制流，不执行 |
| `authRequired(c)` | lookahead 限制为 1，防止未认证大命令误解析 |

**Pipeline**：客户端连续发送多条命令时，`querybuf` 中可能有多条完整命令；循环直到 buffer 耗尽或遇到半包。

### processMultibulkBuffer

解析 `*<argc>\r\n` 后，循环读 `$<len>\r\n<payload>\r\n` 填充 `argv[]`。若数据不完整，标记 `PENDING_CMD_FLAG_INCOMPLETE`，等待下次 `readQueryFromClient` 补全。

## processCommand 与 call

`processCommandAndResetClient` 包装 `processCommand`，负责：

1. `lookupCommand(c->argv, c->argc)` 查命令
2. ACL 检查、集群 slot 检查、事务状态检查
3. `call(c, flags)` 真正执行 handler
4. 重置 `argv`、更新统计、触发 keyspace 通知

```c
int processCommandAndResetClient(client *c) {
    if (processCommand(c) == C_OK) {
        /* 命令计数、slowlog 等 */
    }
    resetClientAfterExecution(c);
    return C_OK;
}
```

## commands.c：命令表与元数据

命令定义源文件在 `src/commands/*.json`，构建时生成 `commands.def`，包含 `redisCommandTable[]`：

```c
void populateCommandTable(void) {
    server.commands = dictCreate(&commandTableDictType);
    for (int j = 0; j < numcommands; j++) {
        struct redisCommand *c = redisCommandTable + j;
        dictAdd(server.commands, c->name, c);
        /* 递归注册子命令，如 CONFIG GET/SET */
    }
}
```

`redisCommand` 结构体携带：

| 字段 | 含义 |
|------|------|
| `name` | 命令名 |
| `proc` | 处理函数，如 `setCommand` |
| `arity` | 参数个数规则（正数精确、负数至少） |
| `flags` | `write`、`readonly`、`fast`、`blocking` 等 |
| `subcommands` | 子命令字典 |

### lookupCommand

```c
struct redisCommand *lookupCommand(robj **argv, int argc) {
    dictEntry *de = dictFind(server.commands, argv[0]->ptr);
    if (!de) return NULL;
    struct redisCommand *cmd = dictGetVal(de);
    if (cmd->subcommands && argc > 1)
        cmd = lookupSubcommand(cmd, argv, argc);
    return cmd;
}
```

模块可通过 `RedisModule_CreateCommand` 动态注册命令，与原生命令共用查找路径。

修改命令元数据的工作流：

```sh
# 1. 编辑 JSON
vim src/commands/set.json
# 2. 重新生成
make -C src commands.def
# 3. 编译
make
```

## 回复路径：addReply 与写事件

命令 handler 通过 `addReply*` 族函数构造 RESP 回复，写入 `c->buf` 或 `c->reply` 链表：

```c
void addReplyBulk(client *c, robj *obj) {
    addReplyLongLongWithPrefix(c, sdslen(obj->ptr), '$');
    addReply(c, obj);
    addReply(c, shared.crlf);
}
```

`beforeSleep` 中调用 `handleClientsWithPendingWrites`，对有待写数据的 client 注册 `AE_WRITABLE` 或直接 `writeToClient`（非阻塞 write）。

```mermaid
sequenceDiagram
  participant C as Client
  participant R as readQueryFromClient
  participant P as processInputBuffer
  participant X as setCommand
  participant W as writeToClient
  C->>R: TCP 数据
  R->>P: querybuf
  P->>X: argv 就绪
  X->>W: addReply OK
  W->>C: RESP 回复
```

## 与 I/O 线程的协作

Redis 8.x 支持 I/O 线程 offload 读/write。I/O 线程可读 socket、做部分解析，但 **命令执行仍在主线程**。`c->running_tid` 标识当前处理线程；主线程从 I/O 线程队列取 client 后执行 `processInputBuffer` 剩余逻辑。

这保证了 Redis **单线程命令执行** 的语义，同时提升多核下的网络吞吐。

## 调试与观测

| 手段 | 作用 |
|------|------|
| `CLIENT LIST` | 查看 `qbuf`、`obl`（输出缓冲长度）、flags |
| `MONITOR` | 实时打印已解析命令 |
| `slowlog get` | 慢命令与 argv |
| `strace -e read,write` | 系统调用级排查 |

常见陷阱：**半包**导致 parse 暂停属正常；**大包**需关注 `client-query-buffer-limit`；**pipeline 过长**会占用 querybuf 内存。

## 小结

- **readQueryFromClient**：socket → `querybuf`，针对大 bulk 优化读长度
- **processInputBuffer**：解析与执行分离，pendingCommands + lookahead 支持 pipeline 与预取
- **RESP**：multibulk 为主，inline 兼容；不完整包等待更多数据
- **commands.c**：JSON → `commands.def` → dict 注册；`lookupCommand` 支持子命令与模块
- **回复**：`addReply*` 构造 RESP，事件循环写回客户端

下一篇进入**键空间**：`redisObject` 如何包装值、`kvstore` 如何组织 slot 级字典。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [anet 与 config 配置](/blog/redis-src-06-anet-config/) |
| 下一篇 | [redisObject 与键空间](/blog/redis-src-08-keyspace/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
