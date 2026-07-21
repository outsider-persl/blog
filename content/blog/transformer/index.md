---
title: "Transformer 架构详解"
description: Self-Attention、Encoder-Decoder 结构与 KV Cache 推理优化
slug: transformer
date: 2026-07-14
categories:
  - AI
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - AI
  - Transformer
  - NLP
---

## 核心问题

序列建模传统靠 RNN 逐步传递状态，长距离依赖难、难并行。Transformer（2017）用 **Self-Attention** 一步关联任意两个 token，**完全并行**，成为 GPT/BERT 等的基础。

> 论文：[Attention Is All You Need](https://arxiv.org/abs/1706.03762)

## 整体结构

```mermaid
flowchart TB
  subgraph enc [Encoder x N]
    MHA1[Multi-Head Self-Attention]
    FFN1[Feed Forward]
    MHA1 --> FFN1
  end
  subgraph dec [Decoder x N]
    MHA2[Masked Self-Attention]
    MHA3[Cross-Attention to Encoder]
    FFN2[Feed Forward]
    MHA2 --> MHA3 --> FFN2
  end
  Input[Input Embedding + PE] --> enc
  enc --> dec
  dec --> Output[Linear + Softmax]
```

**Encoder**：双向看全文，输出上下文表示。  
**Decoder**：自回归生成，只能看左侧（Masked Attention）+ 看 Encoder 输出（Cross-Attention）。

GPT 类只用 **Decoder**；BERT 只用 **Encoder**。

## 关键组件

### 1. Self-Attention

对每个 token 算 Query/Key/Value，注意力权重 = softmax(QKᵀ / √dₖ)，输出 = 权重加权和 V。

见 [注意力机制](attention-mechanism/) 一文。

### 2. Multi-Head

多组 Q/K/V 投影并行，concat 后再投影。不同 head 学不同关系（语法、指代、共现）。

### 3. Positional Encoding

无 recurrence，需注入位置信息。原论文用 sin/cos；现代模型常用 **RoPE**、**ALiBi** 等。

### 4. Feed-Forward Network（FFN）

每个 token 独立的两层 MLP（通常 4× 扩维 + 激活），占参数量大头。

### 5. 残差 + LayerNorm

```
x = LayerNorm(x + Sublayer(x))
```

Pre-LN（Norm 在子层前）训练更稳，LLaMA 等采用。

## 复杂度

| | RNN | Transformer |
|---|-----|-------------|
| 序列长度 n 的时间 | O(n) 步顺序 | O(1) 步（并行） |
| 单层注意力空间 | - | O(n²) 内存/计算 |

长上下文瓶颈在 **n²**，FlashAttention、稀疏注意力、线性注意力是优化方向。

## 训练 vs 推理

| 阶段 | 特点 |
|------|------|
| **训练** | Teacher forcing，并行算全序列 loss |
| **推理** | 自回归，每次生成 1 token，KV Cache 复用历史 K/V 避免重复计算 |

KV Cache 是 LLM 推理优化的核心（见 vLLM、PagedAttention）。

## 从 Transformer 到 LLM

```
Transformer (2017)
  → BERT (Encoder, MLM)
  → GPT (Decoder, LM)
  → Scaling Law + 大 data/compute
  → ChatGPT / LLaMA / ...
```

## 不必死记的数字

原论文：d_model=512，8 heads，6 层 encoder/decoder——**架构模式**才重要：Attention + FFN + 残差 + Norm + 位置编码。

---

**参考**

- [Attention Is All You Need](https://arxiv.org/abs/1706.03762)
- [The Illustrated Transformer (Jay Alammar)](https://jalammar.github.io/illustrated-transformer/)
- [PyTorch nn.Transformer 文档](https://pytorch.org/docs/stable/generated/torch.nn.Transformer.html)
