---
title: "Redis 8.4 源码：Lua 脚本与 Functions"
description: 从 eval.c 与 functions.c 出发，梳理 EVAL/EVALSHA 脚本沙箱、redis.call 伪客户端、Functions 引擎与持久化差异
slug: redis-src-13-script
date: 2026-08-10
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
series_order: 13
---

## 核心问题

Redis 如何在 **单线程事件循环** 里安全地跑用户脚本？Lua 脚本（`EVAL`/`EVALSHA`）与 Redis 7+ 的 **Functions**（`FCALL`）分别解决什么场景，源码里又如何把「脚本里的 Redis 命令」接回主命令路径？

---

## 总览：两条可编程路径

| 维度 | Lua 脚本（`eval.c`） | Functions（`functions.c`） |
|------|----------------------|----------------------------|
| 命令入口 | `EVAL`、`EVALSHA`、`SCRIPT` | `FUNCTION LOAD`、`FCALL`、`FCALL_RO` |
| 持久化 | 脚本体需客户端 `SCRIPT LOAD` 或随 AOF/RDB 重放 | 函数库 **写入 RDB/AOF**，重启自动恢复 |
| 引擎 | 内嵌 Lua（`deps/lua`） | 可插拔 **Engine**（默认 Lua engine） |
| 典型用途 | 短事务、原子多步逻辑 | 长期驻留、版本化函数库 |

```mermaid
flowchart TB
  subgraph client [客户端]
    EVAL[EVAL / EVALSHA]
    FCALL[FCALL]
  end
  subgraph eval_c [eval.c]
    lctx[luaCtx 单例]
    sha[SHA1 脚本缓存 dict]
    fake[lua_client 伪客户端]
  end
  subgraph functions_c [functions.c]
    lib[functionsLibCtx]
    eng[Engine 抽象]
  end
  EVAL --> lctx
  lctx --> fake
  fake --> call[call 命令分发]
  FCALL --> lib
  lib --> eng
  eng --> call
```

---

## eval.c：Lua 脚本子系统

### 全局上下文 `luaCtx`

Redis **整个进程共享一个 Lua 解释器**（`lctx.lua`），而不是每个连接一个 VM——这样内存可控，但脚本之间共享全局 Lua 状态，因此 Redis 在每次 `EVAL` 前后做严格的 **sandbox 清理**。

核心结构（概念）：

```c
struct luaCtx {
    lua_State *lua;              /* 唯一 Lua VM */
    client *lua_client;          /* 伪客户端，脚本内 redis.call 走它 */
    dict *lua_scripts;           /* SHA1(hex) → luaScript* */
    list *lua_scripts_lru_list;  /* LRU 驱逐脚本缓存 */
    unsigned long long lua_scripts_mem;
} lctx;
```

| 组件 | 作用 |
|------|------|
| `lua_scripts` | `EVALSHA` 按 SHA1 查已缓存脚本体 |
| `lua_scripts_lru_list` | 脚本内存超 `lua-scripts-max-cache` 时 LRU 驱逐 |
| `lua_client` | 不连网的真实 `client` 结构，专门用于 `call()` |

### EVAL / EVALSHA 执行路径

1. **取脚本**：`EVAL` 直接传 body；`EVALSHA` 从 `lctx.lua_scripts` 查 SHA1
2. **编译/加载**：`luaL_loadbuffer` → 函数名固定为 `f_<sha1hex>`
3. **设置沙箱**：剥离危险全局（`io`、`os.execute` 等），注入 `redis` 表
4. **`lua_pcall`**：执行脚本
5. **结果转换**：Lua 返回值 → RESP（`luaReplyToRedisReply`）

SHA1 计算在 `sha1hex()`：40 字符 hex + `\0`，与 `SCRIPT LOAD` 返回值一致。

### redis.call / redis.pcall：伪客户端模式

脚本内 **不能** 直接调 C 层命令表，而是走 `luaRedisCallCommand`：

```mermaid
sequenceDiagram
  participant Lua as Lua 脚本
  participant Fake as lua_client
  participant Call as call()
  participant DB as 键空间

  Lua->>Fake: redis.call("SET", "k", "v")
  Fake->>Fake: 填充 argv, cmd
  Fake->>Call: call(fake, REDIS_CALL_FULL)
  Call->>DB: setKey / 其他写路径
  Call-->>Fake: 写入 reply
  Fake-->>Lua: 转为 Lua 类型返回
```

要点：

- **`redis.call`**：命令错误 → Lua error，脚本整体失败（原子性保障）
- **`redis.pcall`**：错误 → 返回 `{false, err}` table，脚本可捕获
- 脚本内命令 **计入 slowlog**、**参与 replication/AOF**（与普通写命令相同）
- 只读脚本可用 `EVAL_RO` / `redis.replicate_commands()` 等机制控制复制行为

### 沙箱与安全

| 机制 | 说明 |
|------|------|
| 库白名单 | 仅保留 `string`、`table`、`math` 等安全库 |
| 执行超时 | `lua-time-limit`（默认 5s），超时后 `SCRIPT KILL` 或 `SHUTDOWN NOSAVE`（仅在 write 脚本且 kill 失败时） |
| 内存上限 | 脚本缓存 LRU + `lua_scripts_mem` 统计 |
| 禁止 fork | 脚本内不可 spawn 子进程 |
| ACL | 脚本以 **发起 EVAL 的用户** 权限执行（Redis 7+） |

### SCRIPT 子命令

| 子命令 | 行为 |
|--------|------|
| `SCRIPT LOAD` | 编译脚本，写入 `lua_scripts`，返回 SHA1 |
| `SCRIPT EXISTS` | 批量查询 SHA1 是否在缓存 |
| `SCRIPT FLUSH` | 清空脚本缓存（同步/异步） |
| `SCRIPT KILL` | 中断正在执行的 **write** 脚本 |

### Lua 调试器（ldb）

`eval.c` 内建 **LDB**（Lua Debug）：`EVAL` 带 `--ldb` 可断点调试。`ldbState` 维护 breakpoints、单步、Redis 命令 trace 列表——生产禁用，读源码理解「脚本如何挂起等待调试客户端输入」即可。

---

## functions.c：Functions 子系统

Redis 7 引入 **Functions**，把「可复用逻辑」从临时脚本提升为 **具名、可版本管理的库**。

### 核心数据结构

```c
struct functionsLibCtx {
    dict *libraries;      /* 库名 → library 对象 */
    dict *functions;      /* 函数名 → function 对象（FCALL 查这个） */
    size_t cache_memory;
    dict *engines_stats;
};
```

每个 **Library** 包含 metadata（engine 名、库名、源码）和 **function 列表**；每个 **Function** 绑定 engine 内的可调用实体。

### Engine 抽象

Functions 不硬编码 Lua，而是通过 **Engine 插件接口** 注册：

- 默认 **Lua engine** 与 `eval.c` 共享底层 Lua 能力，但 **生命周期独立**
- Engine 负责：`create`/`call`/`load`/`unload` 函数库

这样未来可扩展其他语言引擎（架构预留），主流程仍在 `functions.c` 的 `functionsLibCtx` 统一管理。

### FUNCTION LOAD 与持久化

```mermaid
flowchart LR
  LOAD[FUNCTION LOAD REPLACE] --> PARSE[解析 #! engine name 头]
  PARSE --> COMPILE[Engine 编译]
  COMPILE --> REG[注册到 libraries + functions dict]
  REG --> RDB[RDB/AOF 序列化函数库]
  RDB --> RESTART[重启后自动恢复]
```

| 策略 | 含义 |
|------|------|
| `REPLACE` | 同名库覆盖 |
| `APPEND` | 追加新库，冲突报错 |
| `FLUSH` | 清空后加载 |

与 Lua 脚本最大差异：**Functions 是服务器状态的一部分**，RDB 快照和 AOF 重写都会持久化函数库；Lua 脚本只有 SHA 缓存，重启后需客户端重新 `SCRIPT LOAD`（除非 AOF 里有 EVAL 原文）。

### FCALL / FCALL_RO

- `FCALL function_name numkeys key [arg...]`：执行已加载函数
- `FCALL_RO`：只读模式，可路由到 replica（集群/主从只读场景）
- 函数名全局唯一（跨库），由 `functions` dict O(1) 查找

### 与 MULTI / 阻塞命令的交互

Functions 与 Lua 脚本一样走 `call()`，因此：

- 在 `MULTI` 内调用 → 进入事务队列
- 脚本/函数内调用 **阻塞命令**（如 `BLPOP`）→ 特殊处理，可能标记 client 为 blocked 状态（见 `blocked.c`，系列第 12 篇）

---

## eval.c vs functions.c：选型与源码侧对比

| 场景 | 推荐 | 原因 |
|------|------|------|
| 一次性逻辑、客户端已有脚本 | `EVALSHA` | 简单，无需服务端注册 |
| 长期逻辑、多语言团队共享 | `FUNCTION LOAD` + `FCALL` | 持久化、可 ACL 单独授权 |
| 集群跨 slot | 两者都需 **所有 key 在同一 slot**（`CROSSSLOT` 检查） | 与命令层一致 |
| 版本升级 | Functions 库名 + REPLACE | 脚本 SHA 变更需客户端同步 |

源码层面，**最终都汇聚到 `call()`**：

```
EVAL  → lua_pcall → redis.call → lua_client → call()
FCALL → engine->call → （Lua engine 内部同样调 redis API）→ call()
```

理解这一点，就理解 Redis 如何保证脚本/函数与普通命令在 **复制、AOF、ACL、slowlog** 上行为一致。

---

## 关键配置与排障

| 配置 | 默认 | 说明 |
|------|------|------|
| `lua-time-limit` | 5000 ms | 脚本超时 |
| `lua-scripts-max-cache` | 按需 | 脚本 LRU 上限 |
| `busy-reply-threshold` | 5000 ms | 阻塞命令 busy 提示阈值 |
| `enable-protected-configs` | yes | 脚本内限制 `CONFIG SET` 等 |

**慢脚本排查**：

1. `SLOWLOG GET` 看 `eval`/`fcall` 条目
2. `SCRIPT KILL` 终止 write 脚本
3. `LATENCY DOCTOR`（见第 17 篇）看是否脚本占满事件循环

---

## 小结

- **`eval.c`**：单例 Lua VM + SHA1 脚本缓存 + `lua_client` 伪客户端，是 Redis 经典「原子脚本」的实现；安全靠沙箱、超时与 ACL。
- **`functions.c`**：在 Engine 抽象之上管理 **库/函数** 命名空间，并纳入 RDB/AOF 持久化，适合生产级可编程逻辑。
- 二者本质都是 **在 `call()` 外包装一层运行时**；读源码时抓住 `luaRedisCallCommand` 与 `functionsLibCtx` 两条线，其余是生命周期与缓存策略差异。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [事务与阻塞客户端](/blog/redis-src-12-multi-blocked/) |
| → 下一篇 | [RDB、AOF 持久化与 rio](/blog/redis-src-14-persistence/) |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照
