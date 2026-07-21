---
title: "向量检索原理：语义匹配与关键词匹配"
description: BM25 关键词检索、Embedding 语义检索与 Hybrid + Rerank
slug: vector-retrieval
date: 2024-02-14
categories:
  - AI
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - AI
  - RAG
  - 检索
---

## 核心问题

从海量文档中找到与用户问题 **相关** 的内容。两条路线：

1. **关键词匹配**：字面重合（BM25、倒排索引）
2. **语义匹配**：向量空间中的距离（Embedding + ANN）

RAG 系统常 **混合检索 + 重排序**。

## 关键词匹配：BM25

**思路**：倒排索引 + 词频 TF + 逆文档频率 IDF + 文档长度归一化。

```
score(D,Q) = Σ IDF(q_i) · (f(q_i,D) · (k1+1)) / (f(q_i,D) + k1·(1-b+b·|D|/avgdl))
```

| 优点 | 缺点 |
|------|------|
| 精确词匹配强（SKU、错误码） | 「汽车」搜不到「轿车」 |
| 快、可解释 | 同义词、 paraphrase 弱 |

典型引擎：Elasticsearch `match` + BM25（默认相似度）。

> 参考：[Elasticsearch BM25 Similarity](https://www.elastic.co/guide/en/elasticsearch/reference/current/index-modules-similarity.html)

## 语义匹配：向量检索

**流程**：

```mermaid
flowchart LR
  doc[文档] --> embed_d[Embedding Model]
  query[Query] --> embed_q[Embedding Model]
  embed_d --> index[向量索引 ANN]
  embed_q --> search[Top-K 近邻]
  index --> search
```

1. **离线**：文档切块 → Embedding → 写入向量库（Milvus、pgvector、FAISS）
2. **在线**：Query Embedding → ANN 搜索 → Top-K 块

**距离度量**：余弦相似度、内积（归一化后等价）、L2。

### Embedding 从哪来

| 类型 | 示例 | 特点 |
|------|------|------|
| 通用文本 | OpenAI text-embedding-3、BGE、E5 | 语义相似 |
| 多模态 | CLIP | 图文对齐 |
| 领域微调 | 法律/医疗 corpus 上 fine-tune | 术语更好 |

> 参考：[OpenAI Embeddings Guide](https://platform.openai.com/docs/guides/embeddings)

### ANN（近似最近邻）

精确 KNN  O(N) 不可扩展。ANN 用 HNSW、IVF 等结构换精度换速度。

| 库 | 算法 |
|----|------|
| FAISS | IVF, HNSW, PQ |
| Milvus | HNSW 等 |
| pgvector | IVFFlat, HNSW |

**参数**：`ef_search`、`nprobe` 越大越准越慢。

## 混合检索（Hybrid）

```
BM25 Top-50  ─┐
              ├─→ RRF 融合 / 加权 ─→ Reranker ─→ Top-5
向量 Top-50  ─┘
```

**RRF（Reciprocal Rank Fusion）**：按排名倒数加权，无需分数归一化。

**Reranker**：Cross-Encoder（query+doc 拼接过 BERT 打分）精度高、慢，适合对 Top-50 精排。

## 何时用哪种

| 场景 | 推荐 |
|------|------|
| 错误码、型号、专有名词 | BM25 为主 |
| 自然语言问答、 paraphrase | 向量为主 |
| 生产 RAG | Hybrid + Rerank |
| 小规模 (<1w) | 暴力 KNN 也可 |

## 质量关键：切块（Chunking）

| 策略 | 说明 |
|------|------|
| 固定长度 + overlap | 简单，可能断句 |
| 按标题/段落 | 结构感知 |
| 语义切块 | 嵌入相似度断点 |

块太大：噪声多；太小：上下文丢失。通常 256–512 token + 10–20% overlap。

## 评估

- **Recall@K**：正确答案在 Top-K 吗
- **MRR、NDCG**：排名质量
- 端到端：RAGAS 等框架测 faithfulness、answer relevance

---

**参考**

- [Elasticsearch Similarity](https://www.elastic.co/guide/en/elasticsearch/reference/current/index-modules-similarity.html)
- [FAISS Wiki](https://github.com/facebookresearch/faiss/wiki)
- [Milvus Docs](https://milvus.io/docs)
