---
title: "Redis 8.4 源码：事务 MULTI 与阻塞客户端"
description: multi.c 命令队列与 WATCH CAS，blocked.c 的 blockClient/unblockClient 与 BLPOP/XREAD BLOCK
slug: redis-src-12-multi-blocked
date: 2026-08-09
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - 事务
  - 阻塞
series:
  - Redis 8.4 源码阅读
series_order: 12
---

## 核心问题

`MULTI` 后的命令为何不立即执行？`BLPOP` 在空 list 上如何不占用 CPU 干等？前者靠 **事务队列** 延迟 replay，后者靠 **阻塞客户端** 从事件循环摘除、条件满足时再唤醒——二者都深度依赖 `client` 状态机与 `processInputBuffer` 的守卫逻辑。

## 两类机制对比

```mermaid
flowchart TD
  subgraph 事务
    M[MULTI] --> Q[mstate 队列]
    Q --> E[EXEC replay]
    W[WATCH] --> CAS{CAS 检查}
    CAS -->|失败| NIL[空数组]
    CAS -->|成功| E
  end
  subgraph 阻塞
    B[BLPOP / XREAD BLOCK] --> BC[blockClient]
    BC --> RM[暂停读解析]
    BS[blockedBeforeSleep] --> UB[unblockClient]
    UB --> R[回复 + 继续解析]
  end
```

| 机制 | 文件 | 典型命令 | client flags |
|------|------|----------|--------------|
| 事务 | `multi.c` | MULTI/EXEC/DISCARD/WATCH | `CLIENT_MULTI` |
| 阻塞 | `blocked.c` | BLPOP、BRPOP、XREAD BLOCK、WAIT | `CLIENT_BLOCKED` |

## 事务：MULTI / EXEC / DISCARD

Redis 事务**不是**关系库意义的 ACID rollback，而是：

1. **串行批量执行**：EXEC 时命令连续执行，中间无其他 client 命令插入
2. **无 partial rollback**：某条命令失败仍继续后续（除非 `ACL` 等前置失败）
3. **WATCH 乐观锁**：监控 key 变更，EXEC 前被改则整事务 abort

### multiState 结构

```c
typedef struct multiCmd {
    robj **argv;
    int argc;
    struct redisCommand *cmd;
} multiCmd;

typedef struct multiState {
    multiCmd *commands;
    int count, minrez, maxrez;
} multiState;
```

`MULTI` 之后，`processCommand` 不把命令送入 `call`，而是 `queueMultiCommand`：

```c
void multiCommand(client *c) {
    if (c->flags & CLIENT_MULTI) {
        addReplyError(c, "MULTI calls can not be nested");
        return;
    }
    c->flags |= CLIENT_MULTI;
    addReply(c, shared.ok);
}
```

### EXEC：顺序 replay

```c
void execCommand(client *c) {
    if (!(c->flags & CLIENT_MULTI)) {
        addReplyError(c, "EXEC without MULTI");
        return;
    }

    if (isWatchedKeyModified(c)) {
        c->flags &= ~(CLIENT_MULTI|CLIENT_DIRTY_CAS);
        unwatchAllKeys(c);
        addReplyNullArray(c);
        return;
    }

    unwatchAllKeys(c);
    c->flags |= CLIENT_EXECUTING_COMMANDS;

    addReplyArrayLen(c, c->mstate.count);
    for (int j = 0; j < c->mstate.count; j++) {
        c->argc = c->mstate.commands[j].argc;
        c->argv = c->mstate.commands[j].argv;
        c->cmd = c->mstate.commands[j].cmd;
        call(c, CMD_CALL_FULL);
        /* 每条命令回复已追加到 client 输出 */
    }

    c->flags &= ~(CLIENT_MULTI|CLIENT_EXECUTING_COMMANDS);
    resetMultiState(&c->mstate);
}
```

**EXEC 回复**是 RESP array，元素顺序对应队列中每条命令的结果。

### DISCARD

清空 `mstate`，清除 `CLIENT_MULTI`，已 `WATCH` 的 key 可选择性保留（`UNWATCH` 单独取消）。

### WATCH 与 CAS

```c
void watchCommand(client *c) {
    /* 对每个 key: 加入 db->watched_keys */
    /* client 加入 CLIENT_MULTI 前也可 WATCH */
}

void signalModifiedKey(client *c, redisDb *db, robj *key) {
    /* 标记所有 watch 该 key 的 client: CLIENT_DIRTY_CAS */
}
```

- `WATCH foo` 记录 **logical version**
- 其他 client 在 EXEC 前修改 `foo` → `CLIENT_DIRTY_CAS`
- `EXEC` 返回 `(nil)` 数组，事务不执行

适合实现乐观锁：`WATCH` → `GET` → `MULTI` → `SET` → `EXEC`，失败则重试。

### 事务与 processInputBuffer

事务期间 client 仍可 **pipeline** 发送 MULTI 后命令；这些命令在 `processInputBuffer` 中 parse 但只入队。`CLIENT_BLOCKED` 与 `CLIENT_MULTI` 可同时存在（少见），解析逻辑以 flags 组合处理。

```mermaid
sequenceDiagram
  participant C as Client
  participant P as processInputBuffer
  participant Q as mstate
  participant X as call
  C->>P: MULTI
  P->>C: OK
  C->>P: SET k v
  P->>Q: queue
  C->>P: EXEC
  P->>X: replay all
  X->>C: array of results
```

## 阻塞客户端：blockClient

当命令无法立即完成（如 BLPOP 空 list），handler 调用 `blockClient(c, btype)`：

```c
#define BLOCKED_NONE    0
#define BLOCKED_LIST    1   /* BLPOP, BRPOP, BLMOVE */
#define BLOCKED_WAIT    2   /* WAIT  replication */
#define BLOCKED_STREAM  4   /* XREAD BLOCK */
#define BLOCKED_MODULE  5
#define BLOCKED_POSTPONE 6  /* 延迟执行 */

void blockClient(client *c, int btype) {
    c->flags |= CLIENT_BLOCKED;
    c->btype = btype;
    c->blocked_list_node = /* 加入 server.blocked_clients 等结构 */;
    /* 不再处理该 client 的新读事件直到 unblock */
}
```

### processInputBuffer 中的守卫

```c
if (c->flags & CLIENT_BLOCKED || c->flags & CLIENT_UNBLOCKED) break;
```

阻塞 client **暂停解析** querybuf 中后续命令（若有 pipeline），避免乱序。unblock 后恢复。

### BLPOP 流程

```c
void blockingPopCommand(client *c, ...) {
    robj *o = lookupKeyWrite(c, c->argv[1]);
    if (o && o->type == OBJ_LIST && listTypeLength(o) > 0) {
        /* 非阻塞路径：pop + 回复 */
        return;
    }
    /* 空 list：block */
    blockClient(c, BLOCKED_LIST);
    /* 记录等待的 key 列表、timeout */
}
```

当其他 client `LPUSH` 时，`signalKeyAsReady` → `blockedBeforeSleep` 尝试唤醒等待该 key 的 client。

### unblockClient

```c
void unblockClient(client *c) {
    c->flags &= ~CLIENT_BLOCKED;
    c->btype = BLOCKED_NONE;
    /* 构造回复（如 pop 出的 value） */
    addReply*...
    /* 重新注册读事件 */
    if (c->querybuf && sdslen(c->querybuf) > c->qb_pos)
        processInputBuffer(c);
}
```

`CLIENT_UNBLOCKED` 是 unblock 过程中的中间态，防止重入。

### blockedBeforeSleep

在 `beforeSleep`（事件循环每次迭代末尾）调用：

```c
void blockedBeforeSleep(void) {
    blockedBeforeSleepUnblockClients();
    /* 处理 BLOCKED_WAIT、BLOCKED_STREAM 等 */
}
```

| btype | 唤醒条件 |
|-------|----------|
| BLOCKED_LIST | 目标 list 非空或 timeout |
| BLOCKED_STREAM | 新 entry 或 timeout |
| BLOCKED_WAIT | 复制 offset 达成 |
| BLOCKED_MODULE | 模块自定义 |

### 超时

阻塞命令带 `timeout` 秒，到期 unblock 返回 `nil` 或空结果。超时由 **event loop time event** 或 **cron 检查** 驱动。

## WAIT 与复制

`WAIT numreplicas timeout` 阻塞直到至少 N 个 replica 确认当前 offset，实现**同步复制**的 best-effort 语义。实现上 `BLOCKED_WAIT`，复制 ACK 回调中 `unblockClient`。

## 与 I/O 线程、Module 的交互

- I/O 线程读到的数据在 unblock 后由主线程 `processInputBuffer`
- Module `RedisModule_BlockClient` 走 `BLOCKED_MODULE`，模块在合适时机 `RedisModule_UnblockClient`
- `CLIENT PAUSE` 等会 postpone 部分 client，与 blocked 不同机制但共用「暂停处理」概念

## 事务 + 阻塞的组合

- `MULTI` 内 **不能** 包含 `BLPOP` 等阻塞命令（入队后 EXEC 时才会执行，而阻塞语义要求立即 block）
- `EXEC` 本身不阻塞（除非队列里有阻塞命令——会被拒绝或错误）

## 常见坑

| 现象 | 原因 |
|------|------|
| pipeline + BLPOP 卡住 | block 后后续命令不解析 |
| WATCH 后 EXEC 总是 nil | 并发写同一 key |
| 事务中命令报错仍继续 | Redis 事务无 rollback |
| 连接数暴涨 | 大量 blocked client 仍占内存 |

`CLIENT LIST` 可看 `flags=b`（blocked）、`obl` 等。

## 与 Cluster / Sentinel

- Cluster 下 BLPOP 只阻塞本 node 上 key；跨 slot 多 key 阻塞受限
- Sentinel 不使用事务阻塞语义，但复制 `WAIT` 在 failover 场景需谨慎

## 源码阅读路线

1. `multi.c`：`multiCommand` → `execCommand` → `watchForKey`
2. `blocked.c`：`blockClient` / `unblockClient` / `blockedBeforeSleep`
3. `networking.c`：`processInputBuffer` flags 守卫
4. `t_list.c`：`blpopCommand` 调用 blocking pop 通用逻辑
5. `t_stream.c`：`xreadCommand` 的 BLOCK 分支

## 小结

- **MULTI/EXEC**：命令入队 `mstate`，EXEC 时 `call` 逐条 replay；非 ACID rollback
- **WATCH**：乐观 CAS，key 被改则 EXEC 失败返回 null array
- **blockClient**：设置 `CLIENT_BLOCKED`，暂停 `processInputBuffer`
- **unblockClient + blockedBeforeSleep**：条件满足或超时唤醒，回复并继续解析 pipeline
- 理解 flags 与事件循环协作，是读懂「Redis 为何单线程仍能 BLPOP」的关键

本篇为系列第 12 篇，覆盖事务与阻塞语义；下一篇进入 Lua 脚本与 Functions。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [进阶数据类型 Set/ZSet/Stream](/blog/redis-src-11-types-advanced/) |
| 下一篇 | [Lua 脚本与 Functions](/blog/redis-src-13-script/) |
| 完整目录 | [Redis 8.4 源码阅读导读](/blog/redis-src-00-intro/) |
