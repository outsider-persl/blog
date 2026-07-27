---
title: "anet 与 config 配置"
description: Redis anet 网络原语与非阻塞 TCP 设置，以及 config.c 配置项注册、loadServerConfig 与 CONFIG SET/GET
slug: redis-src-06-anet-config
date: 2026-08-03
categories:
  - 中间件
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Redis
  - 源码
  - anet
  - 配置
  - redis.conf
series:
  - Redis 8.4 源码阅读
series_order: 6
---

## 核心问题

`initServer` 里两行代码背后是什么？

```c
server.ipfd = anetTcpServer(..., server.port, server.bindaddr, server.tcp_backlog);
aeCreateFileEvent(server.el, server.ipfd, AE_READABLE, acceptTcpHandler, NULL);
```

**anet** 封装了 socket 创建、bind/listen、非阻塞、TCP_NODELAY 等 **跨平台细节**；而 `server.port`、`server.bindaddr` 来自 **config 系统**——`redis.conf` 如何变成 `server` 结构体里的字段？运行时 `CONFIG SET` 又如何安全修改？

本篇完成 **Phase 1 基础设施** 闭环：网络原语 + 配置加载。源码：`src/anet.c`、`src/anet.h`、`src/config.c`。

---

## anet：薄封装，厚约定

### 设计哲学

anet **不是** 另一个 libevent；它只做 Redis 需要的 **最小 socket 操作集**，统一错误字符串 `err[ANET_ERR_LEN]`，屏蔽 Windows/POSIX 差异（官方仓库含 Win32 分支）。

```c
#define ANET_OK 0
#define ANET_ERR -1
#define ANET_ERR_LEN 256
```

失败时调用方检查返回值，并通过 `err` 缓冲区拿原因——`initServer` 里常见 `redisLog(REDIS_WARNING, "%s", server.neterr)`。

### 核心 API（anet.h）

```c
int anetTcpServer(char *err, int port, char *bindaddr, int backlog);
int anetTcpAccept(char *err, int serversock, char *ip, size_t ip_len, int *port);

int anetNonBlock(char *err, int fd);
int anetEnableTcpNoDelay(char *err, int fd);
int anetCloexec(int fd);

int anetSendTimeout(char *err, int fd, long long ms);
int anetRecvTimeout(char *err, int fd, long long ms);
```

Unix domain、IPv6、TLS 相关在后续 `connection.c` / `tls.c` 层扩展，anet 仍是 **最底层 fd 操作** 的入口之一。

---

## 监听：anetTcpServer

```mermaid
sequenceDiagram
  participant IS as initServer
  participant anet as anetTcpServer
  participant ae as aeCreateFileEvent

  IS->>anet: port bindaddr backlog
  anet->>anet: socket bind listen
  anet-->>IS: listen fd ipfd
  IS->>ae: READABLE acceptTcpHandler
```

典型步骤（概念）：

1. `getaddrinfo` / 解析 bind 地址（`*` → `0.0.0.0` / `::`）
2. `socket(SOCK_STREAM)`
3. `SO_REUSEADDR`（快速重启）
4. `bind` + `listen(backlog)`
5. `anetCloexec` — fork 子进程（RDB save）不继承 listen fd 给子进程误 accept
6. 返回 listen fd

`tcp-backlog` 配置项对应 `listen` 的 backlog，与全连接队列、 `somaxconn`  sysctl 相关。

---

## 接受连接：acceptTcpHandler

```c
void acceptTcpHandler(aeEventLoop *el, int fd, void *privdata, int mask) {
    char cip[128];
    int cport;
    int cfd = anetTcpAccept(server.neterr, fd, cip, sizeof(cip), &cport);
    if (cfd == ANET_ERR) return;

    anetNonBlock(NULL, cfd);
    anetEnableTcpNoDelay(NULL, cfd);

    createClient(cfd);
}
```

### 为什么必须 nonblock + nodelay？

| 设置 | 原因 |
|------|------|
| **nonblock** | ae 不能在 `read` 上阻塞；EAGAIN 时等下次 READABLE |
| **TCP_NODELAY** | 关闭 Nagle，降低小 packet 延迟（RESP 多小段） |
| **CLOEXEC** | 子进程不泄漏 client fd |

**maxclients 检查**、TLS 握手、ACL 等在 `createClient` 及 connection 层完成——anet 只保证 fd **适合事件循环**。

---

## 超时与连接类型演进

8.x 网络栈有 **connection 抽象**（`connection.h`）：TCP、TLS、Unix socket 统一 `connRead`/`connWrite`。anet 创建的 fd 会包装成 `connection` 实例；超时 `anetRecvTimeout` 等仍作用于底层 fd。

读 `networking.c` 时看到 `connRead` 而非裸 `read`，是 **重构后的分层**——anet 负责 **创建与 flags**，connection 负责 **读写语义与统计**。

---

## config 系统概览

### 三类配置来源

```mermaid
flowchart LR
  D[initServerConfig 默认]
  F[redis.conf + include]
  CLI[命令行参数]
  D --> S[server 结构体]
  F --> S
  CLI --> S
  S --> R[CONFIG SET 运行时]
```

### 配置项注册

Redis 8 使用 **结构化 config 注册表**（`config.c` 中大量 `createXXXConfig`）。每个配置项描述：

| 属性 | 含义 |
|------|------|
| name | 如 `maxmemory` |
| type | STRING / INT / ENUM / MEMORY / YESNO / SPECIAL |
| 指针或 setter | 写入 `server.xxx` |
| flags | 是否运行时修改、是否需重启、是否敏感 |

概念示例：

```c
/* 概念示意，非逐字源码 */
{ "port",           CONFIG_TYPE_INT,    &server.port, ... },
{ "maxmemory",      CONFIG_TYPE_MEMORY, &server.maxmemory, ... },
{ "maxmemory-policy", CONFIG_TYPE_ENUM, &server.maxmemory_policy, ... },
{ "appendonly",     CONFIG_TYPE_YESNO,  &server.aof_enabled, ... },
{ "save",           CONFIG_TYPE_SPECIAL, NULL, ... },  /* RDB 快照规则 */
```

**SPECIAL** 类型如 `save ""`、`user default on ...` 需要自定义解析器。

---

## loadServerConfig

```c
void loadServerConfig(char *filename, char *options, int check_for_includes) {
    FILE *fp = fopen(filename, "r");
    /* 逐行:
     *   # 注释
     *   key value ...
     *   include /path/other.conf
     */
}
```

### 解析规则

- 空白与 `#` 注释
- 指令名 **不区分大小写**（惯例小写）
- 多参数用空格分隔（`save 900 1`）
- **`include`** 递归加载，注意循环 include
- 未知指令：启动时报错或警告（取决于版本与 `--ignore-warnings`）

加载发生在 **initServer 之前**，因此 `port`、`dir`、`appendonly` 等已影响监听与持久化路径。

### 与 util 的配合

内存类配置 `maxmemory 2gb` 调用 **`memtoll`**（`util.c`）；数值类用 **`string2ll`**。配置解析是 util 函数的最大用户之一。

---

## CONFIG 命令：运行时读写

### CONFIG GET

```c
void configGetCommand(client *c) {
    /* CONFIG GET maxmemory
     * CONFIG GET *  → 返回所有可读项 */
}
```

支持 glob：`CONFIG GET max*`。只暴露 **允许查询** 的项；敏感项（`requirepass`）可能脱敏显示。

### CONFIG SET

```c
void configSetCommand(client *c) {
    /* 查找配置项 → 校验范围 → 写入 server → 副作用 */
}
```

**副作用示例**：

| 配置 | SET 后可能触发 |
|------|----------------|
| `maxmemory` | 检查是否立即 evict |
| `appendonly yes` | 启动 AOF 子系统 |
| `client-output-buffer-limit` | 更新 limit 结构 |
| `slowlog-log-slower-than` | 仅改阈值 |

并非所有项都允许运行时修改；flags 标记 **IMMUTABLE** 的需重启。

### CONFIG REWRITE

将 **当前内存配置** 写回 `redis.conf`，尽量 **保留注释与顺序**，只更新变更项——便于运维持久化 `CONFIG SET` 结果。实现 `rewriteConfig` 扫描注册表 + 读旧文件合并，逻辑较长但思路是 **声明式配置 + 文本友好**。

---

## 典型配置项与源码落点

| 配置 | server 字段 | 影响 |
|------|-------------|------|
| `port` | `server.port` | anetTcpServer |
| `bind` | `bindaddr` | 监听地址 |
| `tcp-backlog` | `tcp_backlog` | listen |
| `timeout` | `maxidletime` | serverCron 断连 |
| `databases` | `dbnum` | initServer 循环 |
| `maxmemory` | `maxmemory` | evict.c |
| `appendonly` | AOF 状态机 | aof.c, beforeSleep |
| `dir` | 工作目录 | RDB/AOF 路径 |

读某配置 **从 redis.conf 关键字 grep 到 config.c 注册名，再到 initServerConfig 默认值**——三步定位完整行为。

---

## 命令行覆盖

```bash
redis-server /path/redis.conf --port 6380 --bind 127.0.0.1
```

main 解析 argv：**先 conf 后 CLI** 或按实现定义的优先级覆盖。容器场景常用 **仅命令行** 无 conf 文件，全靠默认 + env/参数。

---

## anet + config 协作时序

```mermaid
flowchart TD
  ISC[initServerConfig port=6379]
  LSC[loadServerConfig port 6380]
  IS[initServer anetTcpServer 6380]
  ISC --> LSC --> IS
```

若 conf 写 `port 0`（某些测试场景禁用 TCP），`initServer` 跳过 listen——**配置直接改变启动分支**。

---

## 安全与 ACL 配置

Redis 6+ **`ACL FILE` / 用户指令** 也在 config 体系：

```
user default on nopass ~* &* +@all
user app on >appsecret ~app:* +get +set
```

加载顺序：`ACLInit` 默认用户 → conf 中 `user` 行 → `ACL LOAD` 文件。anet 只负责 **连进来**；**能不能执行命令** 在 `processCommand` 的 ACL 检查。配置与网络 **正交但串联** 于 main 启动链。

---

## 调试与运维建议

```bash
# 校验配置（不启动或干跑）
redis-server /path/redis.conf --test-memory 1

# 运行时查看
redis-cli CONFIG GET port maxmemory appendonly

# 追踪 bind 失败
strace -e bind,listen redis-server --port 6379
```

源码调试：`break loadServerConfig`、`break anetTcpServer`，观察 `server.port` 与返回 fd。

---

## 小结

**anet** 提供 Redis 所需的 **TCP 监听/接受/非阻塞/NODELAY/CLOEXEC** 原语；与 **ae** 组合：listen fd 触发 `acceptTcpHandler`，client fd 触发 `readQueryFromClient`。它 deliberately 保持轻薄，复杂语义在上层 connection/networking。

**config** 通过注册表把 **redis.conf、命令行、CONFIG SET** 映射到 `server` 字段：`initServerConfig` 给默认，`loadServerConfig` 读文件，`CONFIG GET/SET/REWRITE` 服务运行期与持久化。读任何配置行为，**config.c + initServerConfig** 双源对照。

至此 **Phase 0–1 基础设施**（SDS、dict、adlist、zmalloc、util、ae、启动、anet、config）全部就位；下一篇进入 **Phase 2 请求主链路**：网络 I/O、RESP 解析与命令表。

---

## 系列导航

| | |
|---|---|
| 上一篇 | [服务器启动 main/initServer/beforeSleep](/blog/redis-src-05-startup/) |
| 下一篇 | [客户端网络、RESP 解析与命令表](/blog/redis-src-07-networking/) |

**参考**

- Redis 源码 `src/anet.c`, `src/config.c`
- [redis-explain anet / config](https://github.com/outsider-persl/redis-explain/tree/main/src)
- [Redis 配置文档](https://redis.io/docs/management/config/)
- [导读 - 19 篇连载计划](/blog/redis-src-00-intro/)
