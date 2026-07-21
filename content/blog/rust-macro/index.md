---
title: "Rust 宏：原理、框架场景与编写实践"
description: 声明宏与过程宏的原理、serde/tokio 等框架场景，以及 macro_rules 编写实践
slug: rust-macro
date: 2026-07-21
categories:
  - 语言
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Rust
  - Macro
---

## 1. Macro 介绍

**核心问题**：有些逻辑无法在类型系统或普通函数中表达——需要「按语法形状生成代码」，或在编译期做重复代码消除。

Rust 宏在 **编译器展开阶段** 工作，操作的是 TokenStream / AST，不是 C 预处理器的文本替换。展开后的代码再走类型检查，因此比文本宏安全。

| 类型 | 入口 | 特点 |
|------|------|------|
| 声明宏 | `macro_rules!` | 模式匹配 + 模板替换，零额外 crate |
| 过程宏 | `#[proc_macro_derive]` 等 | 用 Rust 写 Rust 代码生成器，可解析任意语法 |

标准库里的 `vec!`、`println!`、`format!` 都是宏——它们需要在编译期根据参数个数/格式串生成不同代码。

> 参考：[The Rust Reference - Macros](https://doc.rust-lang.org/reference/macros.html)

## 2. 主流框架的使用场景

宏在生态里主要解决三类问题，而不是「炫技」：

| 框架/库 | 宏 | 解决什么 |
|---------|-----|----------|
| **serde** | `#[derive(Serialize, Deserialize)]` | 自动为 struct/enum 生成序列化 impl，手写成本极高 |
| **tokio** | `#[tokio::main]` | 将 `async fn main` 包装为运行时入口 |
| **thiserror / anyhow** | `#[derive(Error)]` | 声明式错误类型定义 |
| **tracing** | `#[instrument]` | 自动为函数注入 span 日志 |
| **async-trait** | `#[async_trait]` | 在 trait 中支持 async fn（语言层尚未原生支持时的方案） |
| **sqlx / diesel** | `sqlx::query!` 等 | 编译期 SQL 校验或 DSL 生成 |

**设计规律**：

- **derive 宏**：为数据结构批量生成 trait impl
- **attribute 宏**：改写函数/模块（加 runtime 包装、注入逻辑）
- **function-like 宏**：构建 DSL（`json!`、`format!`）

选宏的标准：**重复模板代码多、且形状可由语法模式描述**。能用泛型 + trait 解决的，优先不用宏。

## 3. 如何编写宏

### 3.1 声明宏 `macro_rules!`

```rust
macro_rules! hashmap {
    ( $( $key:expr => $val:expr ),* $(,)? ) => {
        {
            let mut m = ::std::collections::HashMap::new();
            $( m.insert($key, $val); )*
            m
        }
    };
}
```

关键概念：

- **Matcher**：`$( $key:expr => $val:expr ),*` 重复捕获
- **Transcriber**：`$( m.insert($key, $val); )*` 按捕获展开
- **Fragment specifiers**：`:expr`、`:ident`、`:ty`、`:pat` 等

调试：用 [`cargo expand`](https://github.com/dtolnay/cargo-expand) 看展开结果。

### 3.2 过程宏

独立 crate，`Cargo.toml` 声明：

```toml
[lib]
proc-macro = true
```

三类 API（[RFC 1566](https://rust-lang.github.io/rfcs/1566-proc-macros.html)）：

| API | 用途 |
|-----|------|
| `#[proc_macro_derive(Name)]` | derive 宏 |
| `#[proc_macro_attribute]` | 属性宏 |
| `#[proc_macro]` | 函数式宏 |

常用库：**syn**（解析 Rust 语法）、**quote**（生成 TokenStream）、**proc-macro2**（测试友好）。

过程宏执行在编译期，**不能**做 I/O 或依赖运行时状态；只能根据输入 TokenStream 生成输出。

## 4. 案例

### 案例 A：声明宏——简化重复 match

```rust
macro_rules! match_option {
    ($opt:expr, Some($v:pat) => $some:expr, None => $none:expr) => {
        match $opt {
            Some($v) => $some,
            None => $none,
        }
    };
}
```

### 案例 B：理解 `vec!` 的展开思路

```rust
// vec![1, 2, 3] 本质上类似：
{
    let mut temp = Vec::new();
    temp.push(1);
    temp.push(2);
    temp.push(3);
    temp
}
```

标准库用声明宏 + 重复模式生成上述 push 序列。

### 案例 C：derive 宏能做什么（简化示意）

真实 derive（如 serde）会 parse 输入 struct 的字段，为每个字段生成 `serialize_field` 调用。手写一个最小 derive：

```rust
// 过程宏 crate 中（示意，不可直接编译于普通模块）
#[proc_macro_derive(Hello)]
pub fn hello_derive(input: TokenStream) -> TokenStream {
    // 1. syn::parse_macro_input!(input as DeriveInput)
    // 2. 提取 struct 名
    // 3. quote! { impl Hello for #name { fn hello() { println!("Hi"); } } }
    TokenStream::new()
}
```

实际项目直接用 **syn + quote**，不要自己解析 TokenStream。

### 案例 D：何时不该用宏

```rust
// 泛型即可，不需要宏
fn max<T: Ord>(a: T, b: T) -> T {
    if a > b { a } else { b }
}
```

---

**小结**：宏是编译期代码生成工具。生态里 derive/attribute 宏占主导；自己写宏从 `macro_rules!` 入手，复杂场景用 syn/quote 写过程宏。

**参考**

- [Rust Book - Macros](https://doc.rust-lang.org/book/ch20-05-macros.html)
- [The Little Book of Rust Macros](https://veykril.github.io/tlborm/)
- [serde derive 文档](https://serde.rs/derive.html)
