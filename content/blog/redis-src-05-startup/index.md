---
title: "服务器启动 main/initServer/beforeSleep"
description: Redis main 启动顺序、initServerConfig/initServer 职责划分，以及 beforeSleep 每轮事件循环的收尾工作
slug: redis-src-05-startup
date: 2026-08-02
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - 启动
  - server.c
series:
  - Redis 8.4 源码阅读
series_order: 5
---

## 核心问题

双击 `redis-server` 或 `src/redis-server redis.conf` 之后发生了什么？进程如何从 **静态二进制** 变成 **监听 6379、加载 RDB、进入 aeMain** 的服务器？

答案集中在 `src/server.c`：**main 编排启动顺序**，`initServerConfig` 填默认值，`loadServerConfig` 读配置，`initServer` 建事件循环与键空间，最后 `aeSetBeforeSleepProc` + `aeMain`。而 **`beforeSleep`** 是运行期每轮 poll 前的「收尾车间」——AOF、过期、写回客户端都在这里。

官方 `server.c` 超过 7000 行；本篇按主链路梳理，可对照 [redis-explain/src/server.c](https://github.com/outsider-persl/redis-explain/blob/main/src/server.c) 精简版。

---

## main()：启动总览

```mermaid
flowchart TD
  A[main] --> B[zmalloc_set_oom_handler]
  B --> C[initServerConfig 默认值]
  C --> D[ACLInit / 模块系统等]
  D --> E[parse argv / loadServerConfig]
  E --> F[initServer]
  F --> G[aeSetBeforeSleepProc]
  G --> H[aeMain 永不返回]
```

精简代码：

```c
int main(int argc, char **argv) {
    zmalloc_set_oom_handler(redisOutOfMemoryHandler);
    initServerConfig();
    ACLInit();
    moduleInitModulesSystem();

    /* 命令行: redis-server /path/redis.conf */
    if (argc >= 2 && argv[1][0] != '-')
        loadServerConfig(argv[1], 0, NULL);
    /* 解析 --port --bind 等 */

    initServer();

    aeSetBeforeSleepProc(server.el, beforeSleep);
    aeMain(server.el);

    aeDeleteEventLoop(server.el);
    return 0;
}
```

### 阶段划分

| 阶段 | 函数 | 能否依赖网络/事件循环 |
|------|------|----------------------|
| 默认值 | `initServerConfig` | 否 |
| 读配置 | `loadServerConfig` | 否 |
| 真正启动 | `initServer` | 创建 el、监听 |
| 运行 | `aeMain` | 是 |

**原则**：配置错误应 **在 bind 前 fail**；`initServer` 失败则进程 exit，不进入 aeMain。

---

## initServerConfig：填满 server 默认值

```c
void initServerConfig(void) {
    server.port = 6379;
    server.dbnum = 16;
    server.maxmemory = 0;
    server.maxmemory_policy = MAXMEMORY_NO_EVICTION;
    server.tcp_backlog = 511;
    server.aof_state = AOF_OFF;
    server hz = 10;  /* serverCron 频率相关 */
    /* 数百项：timeout、输出缓冲限制、持久化路径... */
}
```

- 所有 `server.xxx` 字段在此 **有确定初值**
- `redis.conf` 与 `CONFIG SET` 只 **覆盖** 这些默认值
- 新增配置项的惯例：`initServerConfig` 默认值 + `config.c` 注册 + 文档

读配置项时 **先在这里搜字段名**，看默认行为是什么。

---

## loadServerConfig 与命令行

配置来源（优先级从低到高概念上）：

1. `initServerConfig` 硬编码默认
2. `redis.conf` 文件（可 `include` 其他文件）
3. 命令行 `--port 6380` 等

`loadServerConfig` 逐行解析：

```
# 注释
port 6379
maxmemory 2gb
save 900 1
include /path/extra.conf
```

解析器在 `config.c` 里匹配配置项名，调用对应 setter（本篇第 6 篇详述 config）。**main 里在 initServer 之前完成**，保证监听端口、db 数量、AOF 开关等已就绪。

---

## initServer：从配置到可服务

```c
void initServer(void) {
    server.el = aeCreateEventLoop(server.maxclients + CONFIG_FDSET_INCR);
    server.db = zmalloc(sizeof(redisDb) * server.dbnum);

    for (int j = 0; j < server.dbnum; j++) {
        server.db[j].keys = dictCreate(&dbDictType);
        server.db[j].expires = dictCreate(&keyptrDictType);
    }

    populateCommandTable();

    server.ipfd = anetTcpServer(server.neterr, server.port,
                                server.bindaddr, server.tcp_backlog);
    if (server.ipfd != ANET_ERR)
        aeCreateFileEvent(server.el, server.ipfd, AE_READABLE,
                          acceptTcpHandler, NULL);

    /* Unix socket、TLS 监听类似 */

    if (server.cluster_enabled) clusterInit();

    loadDataFromDisk();

    if (server.port != 0)
        redisLog(REDIS_NOTICE, "Ready to accept connections");

    aeCreateTimeEvent(server.el, 1, serverCron, NULL, NULL);
}
```

### 关键步骤解读

**1. 事件循环**

`setsize = maxclients + CONFIG_FDSET_INCR`：fd 数量上限，与 `ulimit -n` 共同约束连接数。

**2. 数据库与 dict**

每个 `redisDb` 两个 dict：`keys`（键空间）、`expires`（过期时间，key 指针为键）。

**3. populateCommandTable**

从 `commands.def`（由 `src/commands/*.json` 生成）注册 **所有命令** 到 `server.commands` dict。`lookupCommand` 依赖此表。

**4. 网络监听**

`anetTcpServer` + `acceptTcpHandler` 注册 READABLE——详见下一篇 anet。

**5. loadDataFromDisk**

按持久化配置加载 **RDB** 和/或 **AOF**，恢复内存键空间。失败策略（`stop-writes-on-bgsave-error` 等）在此体现。

**6. serverCron 定时器**

首个 time event，周期约 `1000/hz` ms，驱动过期采样、复制、统计等 **不必绑在每条命令上** 的维护任务。

---

## 全局 server 结构（概念地图）

`struct redisServer server` 是进程单例，字段极多，按子系统分组记忆：

| 分组 | 示例字段 |
|------|----------|
| 网络 | `el`, `ipfd`, `port`, `bindaddr`, `clients` |
| 数据 | `db`, `dbnum`, `maxmemory` |
| 命令 | `commands`, `slowlog` |
| 持久化 | `aof_state`, `rdb_filename` |
| 复制 | `masterhost`, `repl_backlog` |
| 集群 | `cluster_enabled`, `cluster` |
| 统计 | `stat_numcommands`, `dirty` |

**dirty 计数**：`call()` 里若命令修改了数据，`server.dirty` 增加，触发 AOF 与复制传播——读 `beforeSleep` 的 AOF 刷盘时会看到与 dirty 的配合。

---

## beforeSleep：每轮 poll 前的固定工序

```c
void beforeSleep(aeEventLoop *eventLoop) {
    connTypeProcessPendingData(server.el);

    if (server.cluster_enabled)
        clusterBeforeSleep();

    blockedBeforeSleep();

    if (server.active_expire_enabled)
        activeExpireCycle(ACTIVE_EXPIRE_CYCLE_FAST);

    flushAppendOnlyFile(0);

    handleClientsWithPendingWrites();

    freeClientsInAsyncFreeQueue();

    /* 模块、跟踪、TLS 等钩子 */
}
```

```mermaid
flowchart LR
  BS[beforeSleep]
  BS --> C[cluster / blocked]
  BS --> E[activeExpireCycle FAST]
  BS --> A[flushAppendOnlyFile]
  BS --> W[handleClientsWithPendingWrites]
  BS --> F[freeClientsInAsyncFreeQueue]
```

### 为什么不在命令回调里做？

| 工作 | 放 beforeSleep 的原因 |
|------|----------------------|
| AOF fsync | 批量刷盘，减少 syscall；与 AE_BARRIER 顺序 |
| 写回客户端 | 合并写；避免在 read 回调里嵌套 write |
| 快速过期 | 限时 2ms，不拖慢单条命令 |
| 唤醒阻塞 client | BLPOP 等需要统一调度 |
| 异步释放 client | 延迟 free，避免在回调栈里销毁自身 |

**ae 钩子位置**：在 `aeProcessEvents` **调用 aeApiPoll 之前** 执行——意味着 **先处理上一轮命令的「尾巴」，再等新 I/O**。

### handleClientsWithPendingWrites

命令执行时 `addReply*` 只写内存缓冲；若缓冲非空，client 会被挂到 `clients_pending_write`。beforeSleep 里尝试 **直接 write** 或注册 **WRITABLE** 事件——这是 **回复延迟到 poll 前批量发出** 的关键。

### activeExpireCycle(FAST)

与 **serverCron 里的 SLOW** 模式配合：FAST 在 beforeSleep 限时删除过期 key，SLOW 在 cron 里更大力度采样。读 `expire.c` 时可对照两种模式的时间预算。

---

## serverCron：时间维度的维护

`serverCron` 作为 ae 时间事件周期性运行（非 beforeSleep，但在同一线程）：

- 更新 `server.mstime` 等时钟
- **渐进式 rehash** 辅助（`dictRehashMilliseconds`）
- 客户端超时、`CLIENT TIMEOUT`
- 复制心跳、主从断开检测
- **SLOW activeExpireCycle**
- 统计 `stat_*`、打印 `INFO` 所需累积

beforeSleep 做 **短平快**；serverCron 做 **周期性与较重** 的维护——二者分工避免单点阻塞。

---

## 启动与运行期对照

| | 启动期 (initServer) | 运行期 (aeMain) |
|--|---------------------|-----------------|
| dict | 创建空表 | 命令读写 |
| 命令表 | populateCommandTable | lookupCommand |
| 监听 | anetTcpServer | acceptTcpHandler |
| 数据 | loadDataFromDisk | 命令修改 + 持久化 |
| 定时器 | 注册 serverCron | 周期触发 |

---

## 常见启动失败点

| 现象 | 可能原因 |
|------|----------|
| `Address already in use` | 端口占用 |
| `Can't open the log file` | 权限/路径 |
| `Fatal error loading RDB` | 文件损坏或版本不兼容 |
| `Maximum number of clients reached` | maxclients + fd 上限 |
| 模块加载失败 | `loadmodule` 路径/so 依赖 |

排查顺序：**日志第一行 fatal 消息 → 对应 initServer / loadDataFromDisk / moduleLoad**。

---

## 调试启动链

GDB 断点序列：

```bash
break main
break initServer
break loadDataFromDisk
break aeMain
run redis.conf
```

观察 `server.db[0].keys` 在 `loadDataFromDisk` 前后 `dictSize` 变化；`aeMain` 命中后应 **不再返回**（除非 shutdown）。

---

## 小结

**main** 串联：OOM 钩子 → 默认配置 → ACL/模块 → 读 conf → **initServer** → **beforeSleep 钩子** → **aeMain**。

**initServer** 创建事件循环、db/dict、命令表、监听 socket、加载磁盘数据、注册 cron——是从「配置结构体」到「可接受连接」的分界线。

**beforeSleep** 是运行期每轮 I/O 等待前的 **收尾流水线**：集群/阻塞、快速过期、AOF、写回客户端、异步释放。理解它，就理解 **为什么回复和 fsync 往往略滞后于命令 proc 返回**。

下一篇拆解 **anet 网络封装** 与 **config 配置系统**——initServer 里 `anetTcpServer` 与 main 里 `loadServerConfig` 的细节。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [util 与 ae 事件循环](/blog/redis-src-04-ae/) |
| 下一篇 | [anet 与 config 配置](/blog/redis-src-06-anet-config/) |

**参考**

- Redis 源码 `src/server.c`, `src/server.h`
- [redis-explain server.c](https://github.com/outsider-persl/redis-explain/blob/main/src/server.c)
- [导读 - 命令主链路](/blog/redis-src-00-intro/)
