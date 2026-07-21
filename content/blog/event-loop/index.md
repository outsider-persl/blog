---
title: "事件循环：Node.js 与主流模型对比"
description: Node.js libuv 各阶段、宏任务与微任务，及 Go/Tokio/Netty 模型对比
slug: event-loop
date: 2024-12-03
categories:
  - 运行时
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Node.js
  - 事件循环
  - 异步
---

## 核心问题

单线程（或有限线程）如何同时处理大量 I/O？**事件循环**把「等 I/O」变成「注册回调 + 统一 poll」，I/O 就绪后再执行回调。

## Node.js 事件循环

Node.js 基于 **libuv**，每个进程一个主 loop。阶段顺序（简化）：

```mermaid
flowchart LR
  timers --> pending --> idle --> poll --> check --> close
  poll -->|setImmediate| check
  check -->|next tick| timers
```

| 阶段 | 典型任务 |
|------|----------|
| **timers** | `setTimeout` / `setInterval` 到期回调 |
| **pending** | 系统级 deferred 回调 |
| **poll** | I/O 回调（文件、网络等） |
| **check** | `setImmediate` |
| **close** | `close` 事件回调 |

> 参考：[Node.js Event Loop](https://nodejs.org/en/docs/guides/event-loop-timers-and-nexttick)

### 宏任务 vs 微任务

| 类型 | Node.js 示例 | 触发时机 |
|------|-------------|----------|
| **微任务** | `process.nextTick`、`Promise.then` | 当前阶段结束后、进入下一阶段前清空 |
| **宏任务** | `setTimeout`、`setImmediate`、I/O 回调 | 各 loop 阶段 |

**执行顺序示例**：

```javascript
setTimeout(() => console.log('timeout'), 0);
Promise.resolve().then(() => console.log('promise'));
process.nextTick(() => console.log('nextTick'));
// nextTick → promise → timeout（nextTick 优先于 Promise 微任务）
```

`process.nextTick` 在 Node 中优先级高于 Promise microtask queue——这是 Node 特有，浏览器里没有 nextTick。

### 一次 complete I/O 后的顺序

1. 执行 I/O 回调（poll 阶段）
2. 清空 **microtask queue**（Promise）
3. 清空 **nextTick queue**（Node 实际 nextTick 在 microtask 之前处理，见官方 doc）
4. 进入 check / 下一阶段

> 细节以 [Node 官方 Event Loop 文档](https://nodejs.org/en/docs/guides/event-loop-timers-and-nexttick) 为准。

## 浏览器 JavaScript

| 宏任务 | 微任务 |
|--------|--------|
| `setTimeout`、I/O、UI rendering 前的 task | `Promise.then`、`queueMicrotask`、`MutationObserver` |

每执行完 **一个宏任务**，清空 **全部微任务**，然后可能渲染。

> 参考：[HTML Standard - Event loops](https://html.spec.whatwg.org/multipage/webappapis.html#event-loops)

## 其他语言/框架

| 运行时 | 模型 | 要点 |
|--------|------|------|
| **Python asyncio** | 单线程 event loop + `await` | 协程挂起让出控制权，`loop.run_until_complete` |
| **Tokio (Rust)** | 多线程 work-stealing + task | Future poll 驱动，无 GIL，CPU 任务可 spawn_blocking |
| **Go** | GMP + netpoller | 无显式 event loop；goroutine 阻塞 I/O 时 runtime 调度 |
| **Java NIO + Netty** | Reactor（EventLoopGroup） | 每个 EventLoop 单线程处理 channel 事件 |
| **libevent/libuv** | C 级 loop | Node、部分 Python 绑定底层 |

**对比结论**：

- **Node**：单线程 JS + libuv，CPU 密集会阻塞 loop
- **Go**：M:N 调度，开发者不直接写 loop
- **Tokio**：显式 async/await + 多线程 executor，适合 Rust 生态
- **Netty**：Java 多 Reactor 线程，业务在 EventLoop 上串行

## 实战注意

```javascript
// 错误：在 HTTP handler 里做 CPU 密集计算，阻塞整个 loop
app.get('/hash', (req, res) => {
  for (let i = 0; i < 1e9; i++) {} // 阻塞
  res.send('ok');
});
// 正确：worker_threads / 子进程 / 队列异步化
```

---

**参考**

- [Node.js Event Loop](https://nodejs.org/en/docs/guides/event-loop-timers-and-nexttick)
- [WHATWG Event loops](https://html.spec.whatwg.org/multipage/webappapis.html#event-loops)
- [Tokio - Core concepts](https://tokio.rs/tokio/tutorial)
