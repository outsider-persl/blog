---
title: "注意力机制：Self-Attention 在算什么"
description: Q/K/V、Multi-Head Attention、Mask 与 KV Cache
slug: attention-mechanism
date: 2026-07-13
categories:
  - AI
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - AI
  - Attention
---

## 核心问题

序列中每个 token 该 **看哪些其他 token**、**看多少**？注意力机制用可学习的权重做加权聚合，替代固定窗口或单一隐状态。

> 参考：[Attention Is All You Need](https://arxiv.org/abs/1706.03762)

## Scaled Dot-Product Attention

给定输入 X，学三组投影：

```
Q = XW_Q    K = XW_K    V = XW_V
Attention(Q,K,V) = softmax(QKᵀ / √d_k) · V
```

| 符号 | 含义 |
|------|------|
| Q (Query) | 「我在找什么」 |
| K (Key) | 「我有什么可被匹配」 |
| V (Value) | 「匹配上后取什么内容」 |
| √d_k | 缩放，防止点积过大 softmax 梯度消失 |

**一行理解**：第 i 个 token 的输出 = 所有 token 的 V 的加权和，权重由 i 的 Q 与各 K 的相似度决定。

```mermaid
flowchart LR
  Q[Query token] --> scores[Q·K^T]
  scores --> softmax
  softmax --> weighted[加权 V]
```

## Multi-Head Attention

单头只一种「关注模式」。多头 = 多组 (W_Q, W_K, W_V) 并行，再 concat + 线性投影：

```
MultiHead(X) = Concat(head_1, ..., head_h) W_O
```

不同 head 可分工：局部搭配、长距指代、句法结构等（可解释性研究可见模式，非保证）。

## 三种 Attention 形态（Transformer 内）

| 类型 | Q 来自 | K/V 来自 | 用途 |
|------|--------|----------|------|
| **Self-Attention** | 同一序列 | 同一序列 | Encoder/Decoder 内部关联 |
| **Masked Self-Attention** | Decoder | Decoder（未来位 mask 为 -∞） | 生成时不能偷看未来 |
| **Cross-Attention** | Decoder | Encoder 输出 | 生成对齐输入 |

Mask 实现：在 softmax 前对未来位置加 `-inf`，权重变 0。

## 与 RNN/CNN 对比

| | RNN | CNN | Attention |
|---|-----|-----|-----------|
| 路径长度 | O(n) | O(n/k) 层叠 | O(1) 任意两点 |
| 并行 | 差 | 好 | 好 |
| 可解释性 | 隐状态难读 | 局部 | 权重矩阵可视化 |

代价：**O(n²)** 序列长度内存与计算——长文本的核心瓶颈。

## 推理优化：KV Cache

生成第 t 个 token 时，前面 token 的 K/V 不变，缓存起来避免重复计算：

```
每步只算新 token 的 q，与缓存的 K/V 做 attention
```

现代推理框架（vLLM、TensorRT-LLM）围绕 KV Cache 做内存管理。

## 常见误解

- **不是**「模型真的理解语义」——是统计意义上的关联模式
- **softmax 权重 ≠ 因果解释**，谨慎做「注意力热力图 = 模型理由」
- **Cross-Attention** 在 Diffusion、多模态里同样适用（文本 Q 查图像 K/V）

---

**参考**

- [Attention Is All You Need](https://arxiv.org/abs/1706.03762)
- [The Annotated Transformer](http://nlp.seas.harvard.edu/annotated-transformer/)
