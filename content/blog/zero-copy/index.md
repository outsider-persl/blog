---
title: "Zero-Copy 零拷贝"
description: read/write 到 sendfile、DMA Gather 的数据路径与 Java/Netty 实践
slug: zero-copy
date: 2026-07-10
categories:
  - 系统
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - 操作系统
  - 网络
  - 性能
---

## 核心问题

传统文件发送路径上，数据在用户态与内核态之间 **多次 CPU 拷贝**，CPU 和内存带宽被浪费。零拷贝的目标是 **减少甚至消除 CPU 参与的数据复制**。

## 传统 read + write

**路径**：磁盘 → 内核缓冲区 → 用户缓冲区 → Socket 缓冲区 → 网卡

| 指标 | 数值 |
|------|------|
| DMA 拷贝 | 2 次 |
| CPU 拷贝 | 2 次 |
| 上下文切换 | 4 次 |

```mermaid
sequenceDiagram
    participant App
    participant Kernel
    participant DMA
    participant Disk
    participant NIC

    App->>Kernel: read()
    DMA->>Disk: 读盘
    Disk->>Kernel: 内核缓冲区
    Kernel->>App: CPU 拷贝到用户缓冲区
    App->>Kernel: write()
    App->>Kernel: CPU 拷贝到 Socket 缓冲区
    DMA->>NIC: 发送
```

## mmap + write

文件 **mmap** 到用户态地址空间，与内核缓冲区映射同一物理页，省掉 read 那次 **到用户缓冲区的 CPU 拷贝**。

仍有一次 CPU 拷贝：用户态 write 时，内核把数据拷进 Socket 缓冲区。

| DMA | 2 | CPU 拷贝 | 1 |

> 参考：[Linux man mmap](https://man7.org/linux/man-pages/man2/mmap.2.html)

## sendfile

**核心**：数据不经过用户态，内核直接从文件页缓存拷到 Socket 缓冲区。

```c
sendfile(out_fd, in_fd, offset, count);
```

| DMA | 2 | CPU 拷贝 | 1（部分内核版本） |

Nginx 静态文件、Kafka 消息发送底层常用。

> 参考：[Linux man sendfile](https://man7.org/linux/man-pages/man2/sendfile.2.html)

## sendfile + DMA Gather（Linux 2.4+）

Socket 缓冲区只存 **文件描述符 + 偏移 + 长度**，网卡 DMA **Gather** 直接从内核页缓存取数据。

| DMA | 2 | CPU 拷贝 | **0** |

这才是严格意义上的「零 CPU 拷贝」。

```mermaid
sequenceDiagram
    participant App
    participant Kernel
    participant DMA
    participant Disk
    participant NIC

    App->>Kernel: sendfile()
    DMA->>Disk: 读入页缓存
    Kernel->>DMA: 描述符(地址+长度)
    DMA->>NIC: Gather 直接发送
    Kernel->>App: 返回
```

## splice / tee

在两个 fd（pipe、socket）之间 **内核管道** 转发，适合 proxy；仍零用户态拷贝。

> 参考：[Linux man splice](https://man7.org/linux/man-pages/man2/splice.2.html)

## Direct I/O

绕过页缓存，应用缓冲区与设备 DMA 直传。数据库（MySQL InnoDB）、某些 MQ 场景使用。与「零拷贝」目标一致但语义不同——**不缓存** vs **少拷贝**。

## Java 中的对应 API

| API | 底层 |
|-----|------|
| `FileChannel.transferTo()` | sendfile（OS 支持时） |
| `MappedByteBuffer` | mmap |
| `DirectByteBuffer` | 堆外内存，避免 JVM 堆 ↔ 内核额外拷贝 |

```java
// 文件发送典型写法
try (FileChannel in = new FileInputStream(file).getChannel();
     SocketChannel out = socket.getChannel()) {
    in.transferTo(0, in.size(), out);
}
```

> 参考：[Java FileChannel.transferTo](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/FileChannel.html#transferTo(long,long,java.nio.channels.WritableByteChannel))

## 框架应用

| 框架 | 实现 |
|------|------|
| **Netty** | `FileRegion`（sendfile）、`DirectBuffer`、CompositeByteBuf |
| **Kafka** | 日志顺序写 + sendfile 消费 |
| **Nginx** | `sendfile on;` |
| **RocketMQ** | CommitLog mmap 读 |

## 主要收益

1. **减少 CPU 拷贝次数**——CPU 专注业务
2. **减少上下文切换**——尤其 sendfile 合并 syscall
3. **DMA 承担搬运**——CPU 只下指令
4. **降低内存带宽压力**——高吞吐文件/消息服务关键优化

## 何时考虑

- 静态大文件 HTTP 分发
- MQ 消息 fan-out
- 代理转发（splice）
- **不是**小 payload RPC 的首要优化点

---

**参考**

- [Linux sendfile(2)](https://man7.org/linux/man-pages/man2/sendfile.2.html)
- [Java NIO FileChannel](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/nio/channels/FileChannel.html)
- [Netty FileRegion](https://netty.io/4.1/api/io/netty/channel/FileRegion.html)
