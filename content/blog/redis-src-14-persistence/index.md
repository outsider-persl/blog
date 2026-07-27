---
title: "Redis 8.4 源码：RDB、AOF 持久化与 rio"
description: 从 rdb.c、aof.c、rio.c、bio.c 梳理快照与追加日志、BGSAVE/BGREWRITEAOF fork 模型及统一 I/O 抽象
slug: redis-src-14-persistence
date: 2026-08-11
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
series:
  - Redis 8.4 源码阅读
series_order: 14
---

## 核心问题

进程内存里的键值数据如何 **崩溃可恢复**？Redis 用 **RDB 快照** 与 **AOF 日志** 两条路径，中间靠 **rio 抽象层** 统一读写，慢盘 I/O 则交给 **bio 后台线程**。读源码要先回答：谁在什么时机写盘、fork 后父子各做什么、重启如何重建键空间。

---

## 持久化双轨对比

| 维度 | RDB（`rdb.c`） | AOF（`aof.c`） |
|------|----------------|----------------|
| 形态 | 二进制快照，某一时刻全量 | 追加式写命令（RESP 文本） |
| 触发 | `save` 规则、`SAVE`、`BGSAVE` | 每条写命令 `feedAppendOnlyFile` |
| 恢复速度 | 快（直接反序列化对象） | 慢（重放命令，可 rewrite 压缩） |
| 数据丢失窗口 | 两次快照之间 | 取决于 `appendfsync` |
| 文件体积 | 紧凑 | 重写前可能很大 |

生产常见策略：**RDB 做冷备 + AOF 控丢失**，或仅 RDB（可接受分钟级丢失）。

```mermaid
flowchart TB
  subgraph writePath [写命令路径]
    CMD[call 写命令] --> MEM[内存键空间]
    CMD --> AOF_BUF[aof_buf 追加 RESP]
    CMD --> REP[replicationFeedSlaves]
  end
  subgraph bg [后台任务]
    BGSAVE[BGSAVE fork] --> RDB_FILE[dump.rdb]
    BGREWRITE[BGREWRITEAOF fork] --> AOF_NEW[新 AOF 最小命令集]
    BIO[bio 线程] --> FSYNC[fsync / close / lazy free]
  end
  AOF_BUF --> FLUSH[flushAppendOnlyFile]
  FLUSH --> BIO
  MEM --> BGSAVE
  MEM --> BGREWRITE
```

---

## rio.c：统一 I/O 抽象

RDB 加载/保存、主从全量同步、AOF 重写都通过 **rio** 读写，上层不关心底层是文件、内存还是 socket。

```c
typedef struct _rio {
    size_t (*read)(struct _rio *, void *buf, size_t len);
    size_t (*write)(struct _rio *, const void *buf, size_t len);
    off_t (*tell)(struct _rio *);
    int (*flush)(struct _rio *);
    void *io[3];   /* backend 私有状态 */
    /* checksum / progress 等扩展字段 */
} rio;
```

| Backend | 初始化 | 典型用途 |
|---------|--------|----------|
| **rioFileIO** | `rioInitWithFile(fp)` | `rdbSave` 写磁盘、`rdbLoad` 读文件 |
| **rioBufferIO** | `rioInitWithBuffer(sds)` | 内存中构建 RDB 再一次性写出 |
| **rioConnIO** | 绑定连接 | 主从 **全量同步** 时 master 直接 `rioWrite` 到 replica socket |

上层 API：

- `rioWrite(r, buf, len)` / `rioRead(r, buf, len)`
- `rioWriteBulkObject`：按 Redis 对象类型序列化
- 带 **CRC64** 校验的 rio 变体，RDB 尾部 checksum 防损坏

**设计收益**：`rdbSaveRio(rdb, error)` 同一套逻辑可写文件或网络；测试可用 buffer backend 无需落盘。

---

## rdb.c：快照格式与生命周期

### 文件布局（概念）

```
"REDIS" | ver | [opcode + payload]* | EOF | checksum
```

常见 **opcode**（随版本演进，读 `rdb.h`）：

| Opcode 类 | 含义 |
|-----------|------|
| `SELECTDB` | 切换 db id |
| `RESIZEDB` | 预告 hash 大小，加速 rehash |
| `EXPIRETIME_MS` | key 过期时间 |
| `STRING` / `LIST` / `HASH` / … | 各 type 的对象 payload |
| `MODULE` 类型 | 模块自定义 RDB 钩子序列化 |
| `FUNCTIONS` | Redis 7+ 函数库 blob |

### 保存路径

**阻塞 `SAVE`**：主线程直接 `rdbSave()`，停机式快照。

**后台 `BGSAVE`**：

```c
int rdbSaveBackground(void) {
    if (server.rdb_child_pid != -1) return C_ERR;
    server.rdb_child_pid = fork();
    if (server.rdb_child_pid == 0) {
        /* 子进程：rdbSave() → exit */
    }
    /* 父进程：继续服务，COW 复制页 */
    return C_OK;
}
```

| 阶段 | 父进程 | 子进程 |
|------|--------|--------|
| fork 后 | 正常处理命令 | 遍历 db，写 RDB |
| 写时复制 | 修改的页从共享变私有 | 读到的仍是 fork 时刻视图 |
| 完成 | `rdbSavedHandler` 收 SIGCHLD | exit，父进程 rename 临时文件 |

**fork 成本**：大实例 fork 可能阻塞数百 ms～秒级——`latency.c` 会记录 `fork` 事件（第 17 篇）。

### 加载路径 `rdbLoad`

1. 校验 magic + version
2. 循环读 opcode → 反序列化为 `robj` → `dbAdd` / `setKey`
3. 加载 module 类型需 **module 已加载**（否则报错或 skip）
4. 处理 **RDB 格式版本** 与 **模块 ABI** 兼容性

### 对象序列化 `rdbSaveObject`

每种 `type/encoding` 有对应 save/load 函数（String 的 INT/RAW、Hash 的 listpack/hashtable 等），与 [数据结构篇](/blog/redis/) 的 encoding 一一对应。读 RDB 源码是理解 **encoding 迁移** 的捷径。

---

## aof.c：追加日志与重写

### 写入路径

每条 **写命令** 在 `call()` 末尾（若 `aof_state == AOF_ON`）：

```c
void feedAppendOnlyFile(int dictid, robj **argv, int argc) {
    /* 1. 选 AOF 文件（多文件 AOF 架构下按 db/类型路由） */
    /* 2. 序列化为 RESP 多 bulk */
    /* 3. 追加到 server.aof_buf（内存） */
}
```

在 **`beforeSleep`** 事件循环末尾调用 `flushAppendOnlyFile()`：

| `appendfsync` | 行为 |
|---------------|------|
| **always** | 每条命令后 fsync（bio 线程执行，减轻主线程阻塞） |
| **everysec** | 每秒 fsync 一次（默认，平衡） |
| **no** | 只 write，由 OS 刷盘 |

### 启动重放 `loadAppendOnlyFile`

- 逐条读 RESP → 构造 `argv` → `call(fake_client, REDIS_CALL_NONE)`
- **不触发再次写 AOF**（防止循环）
- Redis 7+ 支持 **Multi Part AOF**（`base.rdb` + `incr.aof`），base 可含 RDB preamble，加快恢复

### BGREWRITEAOF

目标：把当前键空间压缩为 **最小命令集**（如一个 key 最终值 → 一条 `SET`），而非历史上万条 `INCR`。

```mermaid
sequenceDiagram
  participant Parent as 父进程
  participant Child as 子进程
  participant Disk as 磁盘

  Parent->>Child: fork()
  Child->>Disk: 遍历键空间写 temp AOF
  Parent->>Parent: 新命令写 old AOF + aof_rewrite_buf
  Child->>Parent: 完成信号
  Parent->>Disk: 追加 rewrite buf → 原子 rename
```

父进程在 rewrite 期间 **双写**：旧 AOF 保证不丢，完成后切换新文件。

---

## bio.c：Background I/O 线程

Redis 主线程 **绝不能** 长时间 fsync 或 free 巨型对象。`bio.c` 维护 **3 类专用线程**：

| 队列 | 典型任务 |
|------|----------|
| `BIO_CLOSE_FILE` | 关闭大 RDB/AOF 临时 fd |
| `BIO_AOF_FSYNC` | `appendfsync=always` 时的 fsync |
| `BIO_LAZY_FREE` | 异步释放大 key（与 `lazyfree.c` 联动，第 17 篇） |

```c
void bioCreateFsyncJob(int fd, ...) {
    /* 入队 → bio 线程 pthread_cond_wait 唤醒执行 */
}
```

主线程 `bioPendingJobsOfType()` 可查询积压。AOF fsync 延迟过高时，`latency.c` 的 `aof-fsync` 事件会 spike。

---

## RDB 与 AOF 的协作

| 场景 | 行为 |
|------|------|
| 同时开启 | 写路径同时 `feedAppendOnlyFile`；RDB 按 `save` 规则或手动 BGSAVE |
| AOF rewrite 带 RDB preamble | 新 AOF 头部嵌入 RDB，重启 **先加载 preamble 再增量 replay** |
| 复制全量 | master `rdbSaveRio` 写到 replica 连接，与落盘 RDB 同格式 |
| 磁盘满 / 写失败 | `stop-writes-on-bgsave-error` 等配置决定是否拒绝写入 |

---

## 持久化与事件循环

所有 **阻塞主线程** 的操作都尽量后置：

- BGSAVE / BGREWRITE → fork 子进程
- fsync → bio 线程（always 模式）
- AOF buffer flush → `beforeSleep`，批量 write

因此 **持久化尖刺** 常表现为：fork 瞬间延迟、everysec 边界 fsync、rewrite 期间内存上涨（双份 buffer）。

---

## 生产与源码阅读要点

| 主题 | 源码入口 | 关注 |
|------|----------|------|
| 快照 | `rdbSaveBackground` → `rdbSaveRio` | opcode 与 `rdbSaveObject` |
| 恢复 | `rdbLoad` | 版本号、checksum、module |
| AOF 追加 | `feedAppendOnlyFile` | RESP 编码、multi-part |
| 刷盘 | `flushAppendOnlyFile` | appendfsync 三分支 |
| 慢 I/O | `bio.c` | 三队列分工 |
| 抽象层 | `rio.c` | file/buffer/conn 三 backend |

**面试高频**：fork + COW 为何父进程内存会涨？—— rewrite / BGSAVE 期间 **写入触发页复制**；与 **lazy free**、**active defrag** 叠加时更易 OOM。

---

## 小结

- **rio** 是 RDB/AOF/复制的 **统一 I/O 层**，backend 切换不改序列化逻辑。
- **RDB** 走 fork + 全量遍历，适合备份与快速冷启动；**AOF** 记录写命令，配合 rewrite 控制体积。
- **bio** 把 fsync、close、lazy free 移出主线程，是单线程 Redis 能扛持久化的关键补丁。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [Lua 脚本与 Functions](/blog/redis-src-13-script/) |
| → 下一篇 | [主从复制 replication](/blog/redis-src-15-replication/) |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照
