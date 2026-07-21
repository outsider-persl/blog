---
title: "Go GMP 调度模型"
description: Goroutine 的 G/M/P 模型、work stealing、netpoller 与抢占式调度
slug: go-gmp
date: 2026-07-20
categories:
  - 语言
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Go
  - Goroutine
  - 调度
---

## 核心问题

Go 要支撑 **百万级 Goroutine**，但不能给每个 Goroutine 绑定一个 OS 线程（M:N 调度）。GMP 就是 Go runtime 在用户态实现的 **M:N 线程调度模型**。

## G、M、P 是什么

| 角色 | 全称 | 职责 |
|------|------|------|
| **G** | Goroutine | 用户态协程，含栈、PC、状态 |
| **M** | Machine | OS 线程，真正在 CPU 上执行 |
| **P** | Processor | 逻辑处理器，持有本地 G 队列，M 必须绑定 P 才能执行 G |

```mermaid
flowchart LR
  subgraph P_queue [P local run queue]
    G1[G]
    G2[G]
    G3[G]
  end
  M[M OS thread] --> P[P]
  P --> P_queue
  GR[Global run queue] -.->|steal| P
```

> 参考：[Go Scheduler Design Doc](https://golang.org/s/go11sched)

## 调度关键点

### 1. Work Stealing

P 的本地队列空时，从其他 P **偷** 一半 G，或从全局队列取，避免某个 M 空闲而其他 M 积压。

### 2. 系统调用时解绑 P

G 进入阻塞 syscall 时，M 与 P 解绑，P 可以交给其他 M 继续跑队列里的 G——**线程不被一个阻塞调用拖死**。

### 3. network poller

网络 I/O 由 runtime 的 netpoller（epoll/kqueue 等）管理，就绪的 G 重新放入 run queue，**避免 goroutine 阻塞在 read/write 上占用 M**。

### 4. GOMAXPROCS

`runtime.GOMAXPROCS(n)` 决定 **P 的数量**（默认 = CPU 核数）。P 数 = 同时并行执行 Go 代码的上限。

### 5. 抢占式调度（Go 1.14+）

纯 Go 代码长时间不触发函数调用时，旧版本无法切换 G；1.14 起基于 **异步抢占**（signal + stack guard）让 runtime 能打断长时间运行的 G，降低尾延迟。

> 参考：[Go 1.14 release notes - Preemption](https://go.dev/doc/go1.14#runtime)

## Goroutine 栈

- 初始栈很小（约 2KB），**动态扩缩**（分段栈 → 连续栈）
- 对比 OS 线程默认 MB 级栈，这是 M:N 能开大量 G 的基础

## 与线程、协程对比

| | OS Thread | Goroutine |
|---|-----------|-----------|
| 创建成本 | 高（内核参与） | 低（用户态） |
| 栈 | MB 级固定 | KB 级可增长 |
| 调度 | 内核 | Go runtime（GMP） |
| 切换 | 内核态，成本高 | 用户态，成本低 |

## 实战含义

```go
// 开 10 万个 G 做 I/O 没问题；开 10 万个 thread 会崩
for i := 0; i < 100000; i++ {
    go func() {
        resp, _ := http.Get("https://example.com")
        resp.Body.Close()
    }()
}
```

**注意**：

- CPU 密集任务开再多 G 也不会超过 `GOMAXPROCS` 的并行度，反而增加调度开销
- 阻塞操作（无 netpoller 覆盖的）仍会占住 M
- 不要用 `runtime.NumGoroutine()` 做精确并发控制，用 channel / semaphore / worker pool

## 调试

```bash
GODEBUG=schedtrace=1000,scheddetail=1 go run main.go  # 每 1s 打印调度 trace
```

`pprof` 看 goroutine 阻塞：`go tool pprof http://localhost:6060/debug/pprof/goroutine`

---

**参考**

- [Go Scheduler Design Doc](https://golang.org/s/go11sched)
- [The Go Memory Model](https://go.dev/ref/mem)
- [Analysis of the Go runtime scheduler (2019)](https://www.ardanlabs.com/blog/2018/08/scheduling-in-go-part1.html)
