---
title: "Redis 8.4 源码：Redis 模块系统 Module API"
description: 从 module.c 与 redismodule.h 梳理 MODULE LOAD、RedisModule_OnLoad、命令注册、自定义类型与 RM_* API 实现路径
slug: redis-src-18-module
date: 2026-08-15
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
series_order: 18
---

## 核心问题

Redis 如何在 **不重编译核心** 的情况下扩展新命令、新数据类型？`module.c` 实现动态加载 `.so` 与 **RedisModule API**；`redismodule.h` 是模块作者看到的稳定 C 头文件。读源码要弄清：加载生命周期、命令如何挂进 `call()`、模块类型如何参与 RDB/AOF/复制。

---

## 模块在系统中的位置

```mermaid
flowchart TB
  Conf[redis.conf loadmodule] --> Load[moduleLoad]
  CLI[MODULE LOAD path.so] --> Load
  Load --> dlopen[dlopen + dlsym OnLoad]
  dlopen --> Reg[注册命令 / 类型 / 事件]
  Reg --> CmdTable[server.commands dict]
  Client[客户端命令] --> PC[processCommand]
  PC --> MC[moduleCallCommand]
  MC --> RM[模块 cmdfunc]
  RM --> RMAPI[RM_* 键空间 API]
  RMAPI --> Core[setKey / lookupKey / addReply]
```

Redis 8.4 **bundled modules**（RedisJSON、RediSearch、RedisBloom 等）与第三方 `.so` **同一套 API**；差别在构建时 `BUILD_WITH_MODULES=yes` 静态链接或运行时 `loadmodule`。

---

## 加载与卸载生命周期

### 启动：`moduleInitModulesSystem`

- 解析 `redis.conf` 中 **`loadmodule /path/to/mod.so [args]`**
- 对每个模块调用 **`moduleLoad()`**

### `MODULE LOAD`

```c
void moduleLoadCommand(client *c) {
    /* 1. dlopen(path, RTLD_NOW | RTLD_LOCAL) */
    /* 2. dlsym(handle, "RedisModule_OnLoad") */
    /* 3. 创建 RedisModuleCtx，调用 OnLoad(ctx, argv, argc) */
    /* 4. 失败则 dlclose，成功则加入 modules 列表 */
}
```

### 模块入口（模块作者实现）

```c
int RedisModule_OnLoad(void *ctx, RedisModuleString **argv, int argc) {
    if (RedisModule_Init(ctx, "mymodule", 1, REDISMODULE_APIVER) == REDISMODULE_ERR)
        return REDISMODULE_ERR;
    if (RedisModule_CreateCommand(ctx, "my.cmd", MyCmdFunc,
          "write deny-oom", 1, 1, 1) == NULL)
        return REDISMODULE_ERR;
    return REDISMODULE_OK;
}

int RedisModule_OnUnload(void *ctx) {
    return REDISMODULE_OK;
}
```

| 阶段 | 责任方 |
|------|--------|
| `RedisModule_Init` | 绑定 API 函数指针表、模块名 |
| `CreateCommand` | 向核心注册命令名与 flags |
| `OnUnload` | 清理资源（卸载路径较少用） |

### 卸载 `MODULE UNLOAD`

- 检查无活跃调用、类型无残留 key
- `OnUnload` → 注销命令 → `dlclose`

---

## redismodule.h：API 面

头文件 **1000+ 行**，对模块暴露 **稳定 ABI 宏**（`REDISMODULE_EXPORT` 等）。核心类别：

| 类别 | 示例 API |
|------|----------|
| 命令 | `CreateCommand`、`GetCommand`、`AutoMemory` |
| 回复 | `ReplyWithLongLong`、`ReplyWithArray`、`ReplyWithError` |
| 键空间 | `OpenKey`、`StringSet`、`HashSet`、`KeyType` |
| 字符串对象 | `CreateString`、`FreeString`、`StringPtrLen` |
| 自定义类型 | `TypeCreate`、`TypeSetValue`、`Save/load` RDB 回调 |
| 事件 | `SubscribeToServerEvent`（fork、flush、swapdb…） |
| 阻塞 | `BlockClient`、`UnblockClient`、`AbortBlock` |
| 集群 | `GetClusterInfoList`、`IsBlockedReplyRequest` |

模块 **不** 直接 include `server.h`；所有交互经 **`RedisModuleCtx`** 与 **`RedisModuleKey`** 不透明指针，核心在 `module.c` 内转换为内部 `client` / `robj`。

---

## 模块命令执行：moduleCallCommand

客户端发送已注册的模块命令名 → `processCommand` 识别 `cmd->proc == moduleCallCommand`：

```mermaid
sequenceDiagram
  participant C as Client
  participant Core as module.c
  participant Mod as module.so

  C->>Core: MYMODULE.MYCMD arg
  Core->>Core: 创建/复用 RedisModuleCtx
  Core->>Core: 绑定当前 client 到 ctx
  Core->>Mod: cmdfunc(ctx, argv, argc)
  Mod->>Core: RM_OpenKey / RM_StringSet
  Core->>Core: 内部 setKey / lookupKey
  Mod->>Core: RM_ReplyWith*
  Core->>C: RESP 回复
```

### 命令 flags（CreateCommand 字符串）

| Flag | 含义 |
|------|------|
| `write` / `readonly` | 写/读，影响 replica、ACL |
| `deny-oom` | 内存超限时拒绝 |
| `blocking` | 可能 block client |
| `getkeys-api` | 提供 RM_IsKeysPositionRequest |
| `cluster` | 集群可用 |

与原生命令一样参与 **ACL**、**slowlog**、**AOF/replication**（写命令）。

---

## 自定义数据类型

模块可注册 **`RedisModuleType`**，而不仅是命令：

```c
RedisModuleType *t = RedisModule_CreateDataType(ctx, "mytype-v1",
    MYTYPE_ENC_VERSION, type_methods);
```

`type_methods` 含：

| 回调 | 用途 |
|------|------|
| `rdb_load` / `rdb_save` | RDB 持久化 |
| `aof_rewrite` | AOF 重写时编码 |
| `free` | 内存释放 |
| `digest` | DEBUG DIGEST |
| `mem_usage` | MEMORY USAGE |
| `unlink` | 异步删除 |

键在内部仍是 `robj`，`type=OBJ_MODULE`，`ptr` 指向模块 value + `RedisModuleType` 元数据。复制流中模块 key 走 **专有 RDB 包装 opcode**（见 `rdb.c` `RDB_TYPE_MODULE_*`）。

---

## RM_* 如何实现「调回核心」

以 `RM_StringSet` 为例（概念路径）：

1. 从 `RedisModuleKey` 解出内部 `robj *key`、db id
2. 校验 key 模式（写权限、WATCH、集群 slot）
3. 调 **`setKey(c, db, key, value, flags)`**
4. 触发 expire、信号、 **tracking 失效**、**replicationFeedSlaves**

因此模块命令与 **`SET`** 在副作用链路上 **同源**——这是模块语义正确性的基础。

### AutoMemory

`RedisModule_AutoMemory(ctx)` 在命令结束自动 `FreeString` 等，减少模块侧泄漏；核心在 `moduleCallCommand` 末尾做 pool 清理。

---

## 阻塞模块与线程

模块可在 cmdfunc 内：

```c
RedisModule_BlockClient(ctx, NULL, reply_callback, timeout_callback, 0);
/* 在另一个线程完成工作后 RedisModule_UnblockClient */
```

核心 **`blocked.c`** 挂起 client，事件循环继续；unblock 时由主线程回调 **reply_callback**。  
**规则**：除 documented API 外，**worker 线程不得直接调 RM_* 非线程安全 API**。

---

## 与 bundled modules 的关系

| 模块 | 能力 |
|------|------|
| RedisJSON | JSON 文档类型 + JSONPath 命令 |
| RediSearch | 倒排索引、查询语言 |
| RedisTimeSeries | 时序压缩 |
| RedisBloom | Bloom / Cuckoo 等概率结构 |
| vector-sets | 向量检索（8.x） |

源码在仓库 `modules/` 目录，构建产物为 `.so` 或由 `--loadmodule` 加载。读 **helloworld.c**（`src/modules/`）是入门最小示例。

---

## 安全与运维

| 主题 | 说明 |
|------|------|
| 动态库信任 | `MODULE LOAD` 等同运行原生代码，需 ACL 限制 |
| **`enable-module-command no`** | 禁止 MODULE LOAD/UNLOAD |
| 持久化 | 模块必须在 RDB/AOF 加载 **前** 已 loadmodule，否则数据无法解码 |
| 升级 | 自定义 type 的 **encoding version** 需向前兼容或迁移 |
| 集群 | 模块命令默认需所有节点加载相同模块 |

---

## 源码阅读路线

1. **`moduleInitModulesSystem` / `moduleLoad`** — 加载链
2. **`moduleCallCommand`** — 命令入口
3. **`RM_StringSet` / `RM_OpenKey`** — 键空间桥接
4. **`moduleTypeLoadRdb` / `moduleSaveRdb`** — 持久化
5. **`src/modules/helloworld.c`** — 作者视角样例
6. **`redismodule.h`** — API 索引（按功能块扫）

配合 **第 14 篇** RDB/AOF、**第 15 篇** 复制，理解模块数据如何 **跨重启、跨节点** 一致。

---

## 小结

- **module.c** 是 Redis 的 **插件宿主**：dlopen、命令路由、类型系统、阻塞回调。
- **redismodule.h** 定义模块可见边界；实现层把 RM_* 映射到 **`client` + `call()` + `setKey`** 核心路径。
- 生产读 bundled 模块源码时，抓住 **自定义 type 的 RDB/AOF 钩子** 与 **命令 flags**，即可对齐核心子系统行为。

---

## 系列导航

| 篇目 | 主题 |
|------|------|
| ← 上一篇 | [内存淘汰、碎片整理与 I/O 线程](/blog/redis-src-17-memory/) |
| 系列完结 | Redis 8.4 源码阅读 · 第 13–18 篇（脚本 → 模块） |

**本系列**：Redis 8.4 源码阅读 · 基于 `redis-explain` 与官方 `redis/src` 对照

**延伸阅读**：[Redis 数据结构](/blog/redis/) · [Redis Modules 官方文档](https://redis.io/docs/latest/develop/reference/modules/)
