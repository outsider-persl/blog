---
title: "线上问题排查实战"
description: CPU/OOM/延迟飙高的排查流程、指标与常用工具
slug: online-troubleshooting
date: 2023-11-30
categories:
  - 工程
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - 运维
  - 排查
  - 性能
---

## 核心原则

线上排查不是猜，是 **假设 → 证据 → 收敛**。先恢复业务（止血），再根因分析（治本）。

## 通用流程

```mermaid
flowchart TD
  alert[告警/反馈] --> scope[定范围: 全站还是单接口]
  scope --> metric[看指标: 错误率延迟饱和度]
  metric --> change[对变更: 发布配置流量]
  change --> drill[下钻: 日志链路单实例]
  drill --> fix[修复/回滚]
  fix --> post[复盘]
```

## 1. 先问四个问题

| 问题 | 目的 |
|------|------|
| 什么时候开始？ | 对齐发布、促销、上游变更 |
| 影响面多大？ | 全量 / 单租户 / 单 AZ |
| 可复现吗？ | 决定能否抓现场 |
| 最近变更？ | 发布、配置、DB 迁移、DNS |

## 2. 指标三板斧（USE + RED）

**资源层 USE**（Utilization 利用率、Saturation 饱和度、Errors 错误）：

- CPU、内存、磁盘 IO、网络、连接池使用率

**服务层 RED**（Rate 流量、Errors 错误率、Duration 延迟）：

- QPS、5xx 比例、P99 延迟

**JVM 补充**：GC 频率/停顿、堆使用、线程数。

## 3. 典型场景

### CPU 100%

```bash
# 找热点线程
top -Hp <pid>
printf '%x\n' <tid>
jstack <pid> | sed -n '/<hex_tid>/,/^"/p'
```

- **大量 RUNNABLE + 业务栈**：代码热点或正则灾难
- **大量 BLOCKED**：锁竞争，查 jstack 等锁
- **GC 线程忙**：内存问题，先 `jmap -histo:live` 看对象分布

### 内存泄漏 / OOM

1. `-XX:+HeapDumpOnOutOfMemoryError` 保留 dump
2. MAT / VisualVM 看 **GC Roots → 泄漏路径**
3. 常见：静态 Map 缓存无上限、ThreadLocal 未 remove、类加载器泄漏

### 接口 P99 飙高

1. **链路追踪**（Jaeger/SkyWalking）：哪一段 span 变长
2. 下游超时？DB 慢查询？锁等待？
3. MySQL：`SHOW PROCESSLIST`、慢日志、`EXPLAIN`

```sql
-- 正在执行的 SQL
SELECT * FROM information_schema.processlist WHERE command != 'Sleep';
```

### 间歇性 502 / 连接拒绝

- 上游超时短于下游处理时间
- 连接池耗尽（HTTP client / DB pool）
- 文件句柄 / 端口耗尽：`lsof -p <pid> | wc -l`

## 4. 日志怎么查

**结构化日志** 带 `traceId`、`userId`、`uri`：

```bash
# 按 traceId 串一次请求
grep 'traceId=abc123' app.log | jq .

# 错误聚合
grep 'ERROR' app.log | awk '{print $NF}' | sort | uniq -c | sort -rn | head
```

避免只看 ERROR：WARN 里的 timeout 往往是前兆。

## 5. 止血手段

| 手段 | 适用 |
|------|------|
| 回滚 | 发布相关，最快 |
| 扩容 | 流量冲击、非 bug |
| 降级/限流 | 保护核心路径 |
| 熔断下游 | 坏依赖拖垮全站 |
| 切流量 / 读副本 | 单 AZ 或主库问题 |

## 6. 复盘模板

- **现象**：时间线、影响
- **根因**：技术 + 流程（为何没测出）
- **修复**：短期 / 长期
- **行动项**：监控补点、自动化测试、runbook

## 工具清单

| 类型 | 工具 |
|------|------|
| JVM | jstack、jmap、async-profiler、Arthas |
| 系统 | top、vmstat、iostat、tcpdump |
| 链路 | OpenTelemetry、SkyWalking |
| 日志 | Loki/ELK + traceId |
| DB | 慢日志、pt-query-digest |

---

**要点**：保留变更记录；监控先于排查；dump/stack 第一时间抓，现场过了难复现。

**参考**

- [Google SRE - Monitoring](https://sre.google/sre-book/monitoring-distributed-systems/)
- [Arthas 官方文档](https://arthas.aliyun.com/doc/)
