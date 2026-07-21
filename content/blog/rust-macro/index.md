---
title: "Rust 宏：原理、框架场景与编写实践"
description: 官方定义、Token 展开模型、与 C/C++ 对比，声明宏/过程宏规则与实战，以及何时别用宏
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

## intro

> The functionality and syntax of Rust can be extended with custom definitions called macros. They are given names, and invoked through a consistent syntax: `some_extension!(...)`.
>
> There are two ways to define new macros:
>
> - **Macros by Example** define new syntax in a higher-level, declarative way.
> - **Procedural Macros** define function-like macros, custom derives, and custom attributes using functions that operate on input tokens.

翻译：

> Rust 可以通过名为宏的自定义定义来扩展功能和语法；宏有名字，通过统一形式调用：`some_extension!(...)`。
>
> 定义方式分两种：**宏-by-Example（声明宏）** 用声明式、更高层的模式匹配定义新语法；**过程宏** 用操作输入 Token 的函数，实现类函数宏、自定义 derive 和自定义属性。

参考：[The Rust Reference - Macros](https://doc.rust-lang.org/reference/macros.html)

Rust 宏是编译期语法扩展，属于零成本抽象——生成逻辑全在编译期跑完，展开结果是普通 Rust 代码，运行时无宏本身的开销。底层统一模型：**输入 TokenStream → 处理 → 输出 TokenStream**。

声明宏用 `macro_rules!` 写模板，调用 `name!()`，和业务代码同 crate，适合简单重复生成。**过程宏**底层是标准 Rust 函数，入参/出参都是 `TokenStream`，必须独立 crate（`proc-macro = true`），不能和业务代码混包；crate 内只做静态 Token 处理，不能引入运行时依赖、不能做 I/O、不能调用业务逻辑。三类过程宏靠**函数上的标记**区分，标记本身不是宏：

| 函数标记 | 类别 | 作用对象 | 典型 |
|----------|------|----------|------|
| `#[proc_macro_derive(Trait)]` | 派生宏 | `struct` / `enum` / `union` | `#[derive(Serialize)]` |
| `#[proc_macro_attribute]` | 属性宏 | 任意项（fn、struct、mod、impl…） | `#[tokio::main]`、`#[instrument]` |
| `#[proc_macro]` | 类函数宏 | 独立表达式 `name!(args)` | `sqlx::query!(...)`、`json!{}` |

使用场景：可变参数、DSL、按类型形状批量生成 impl、给语法项注入/包装逻辑——标准库 `vec!`、serde、tokio 都是这条路。

---

## 对比 C/C++

### C：文本替换

```c
#define MAX(a, b) ((a) > (b) ? (a) : (b))
int x = MAX(i++, j++);
// 预处理输出（字符级粘贴，不过类型检查）：
// int x = ((i++) > (j++) ? (i++) : (j++));
```

流程：**源码 → 预处理器文本替换 → 编译器**。

### Rust：Token 展开

```rust
macro_rules! max {
    ($a:expr, $b:expr) => {{
        let a = $a;
        let b = $b;
        if a > b { a } else { b }
    }};
}
let x = max(i + 1, j + 1);
// 展开成 Token 树 → 再走 type check / borrow check
```

流程：**源码 → Token 树 → 宏展开 → 类型检查 → 借用检查 → 代码生成**。

| | C/C++ `#define` | Rust 宏 |
|---|-----------------|---------|
| 处理对象 | 文本 | TokenStream |
| 展开后类型检查 | 否 | 是 |
| 坑 | 重复求值、优先级 | 报错绕、编译慢 |

---

## 规则

跟用 Netty 得先知道 `ChannelPipeline` 一样，写/读宏先过这几条。

### 声明宏

```rust
macro_rules! name {
    ( $pat:ty ) => { ... };              // 单条规则
    ( $( $i:ident ),+ $(,)? ) => { ... }; // 重复 + 可选尾逗号
}
```

常用 fragment：`:expr` `:ident` `:ty` `:pat` `:literal` `:tt`。捕获 `$( ... ),*`，模板里 `$( ... )*` 展开。跨 crate 路径写 `::std` 等绝对路径。调试：`cargo expand`。

### 过程宏

```toml
# macro_crate/Cargo.toml
[lib]
proc-macro = true
```

```rust
// 派生宏：标记这个函数处理 derive 输入
#[proc_macro_derive(Serialize)]
pub fn derive_serialize(input: TokenStream) -> TokenStream { /* syn + quote */ }

// 属性宏：处理被 #[...] 修饰的任意项
#[proc_macro_attribute]
pub fn my_attr(args: TokenStream, input: TokenStream) -> TokenStream { /* ... */ }

// 类函数宏：处理 xxx!(...) 里的 Token
#[proc_macro]
pub fn query(input: TokenStream) -> TokenStream { /* ... */ }
```

解析/生成用 **syn** + **quote!**。业务 crate 依赖过程宏 crate 使用；过程宏 crate 里不写业务、不连网。

### 使用原则

重复模板多、形状由语法决定 → 宏；泛型 + trait 能表达 → 别用宏。生态里记两个就够：**serde**（派生宏生成序列化 impl）、**tokio**（属性宏包装 `async fn main`）。

---

## 实战

### 路由表（声明宏）

```rust
macro_rules! routes {
    ( $( $path:literal => $handler:ident ),* $(,)? ) => {
        fn register(app: &mut axum::Router) {
            $( app.route($path, axum::routing::get($handler)); )*
        }
    };
}
routes! { "/health" => health, }
```

### 测试事务回滚（声明宏）

```rust
macro_rules! with_tx {
    ( |$conn:ident| $body:block ) => {{
        let mut $conn = pool.get().await.unwrap();
        let tx = $conn.begin().await.unwrap();
        let out = $body;
        tx.rollback().await.ok();
        out
    }};
}
```

---

## 别滥用

| 场景 | 原因 |
|------|------|
| 函数/泛型/trait 够用 | 宏不参与 trait 解析，IDE 跳转差 |
| 要稳定公开 API | 报错指向宏调用行，定位成本高 |
| 想单步调试「宏里」的逻辑 | 只能调试展开后的代码 |
| 过程宏里做 I/O 或引运行时库 | 构建不可复现；也违反 proc-macro crate 边界 |
| 深层嵌套 DSL | review 必须 `cargo expand` |

声明宏另有一个老坑：模板里 `$e` 写两次就求值两次，先绑局部变量。

宏是编译期 codegen，不是万能补丁。读代码认 `!` 和 `#[derive]` / `#[attr]`；写代码从 `macro_rules!` 起；复杂 AST 上 syn/quote；不确定就 expand。

**参考**

- [The Rust Reference - Macros](https://doc.rust-lang.org/reference/macros.html)
- [The Little Book of Rust Macros](https://veykril.github.io/tlborm/)
- [cargo-expand](https://github.com/dtolnay/cargo-expand)
