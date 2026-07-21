---
title: "Rust 宏入门：从 macro_rules! 到过程宏"
date: 2026-07-21
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Rust
  - Macro
  - 系统编程
---

Rust 的宏（Macro）是一种在编译期进行代码生成的元编程机制。与 C/C++ 的文本替换宏不同，Rust 宏基于 AST 操作，类型安全且可控。

## 为什么需要宏

宏适合解决以下问题：

- **减少重复代码**：为多种类型生成相似的 impl 或 match 分支
- **构建 DSL**：如 `vec![]`、`println!()` 等标准库宏
- **编译期计算**：在类型系统无法表达时，用宏生成所需代码

## 声明宏：macro_rules!

声明宏是最常用的宏形式，通过 `macro_rules!` 定义：

```rust
macro_rules! say_hello {
    () => {
        println!("Hello, macro!");
    };
    ($name:expr) => {
        println!("Hello, {}!", $name);
    };
}

fn main() {
    say_hello!();
    say_hello!("Rust");
}
```

### 匹配规则

每条规则形如 `($pattern) => { $body }`。常见片段类型（fragment specifier）：

| 片段 | 含义 | 示例 |
|------|------|------|
| `$x:expr` | 表达式 | `1 + 2` |
| `$x:ident` | 标识符 | `foo` |
| `$x:ty` | 类型 | `i32` |
| `$x:pat` | 模式 | `Some(x)` |
| `$x:stmt` | 语句 | `let x = 1;` |
| `$x:block` | 代码块 | `{ ... }` |
| `$x:item` | 项（函数、结构体等） | `fn foo() {}` |

### 重复模式

用 `$(...)*` 或 `$(...)+` 匹配重复片段：

```rust
macro_rules! vec {
    ( $( $x:expr ),* $(,)? ) => {
        {
            let mut v = Vec::new();
            $( v.push($x); )*
            v
        }
    };
}

fn main() {
    let v = vec![1, 2, 3];
    assert_eq!(v, vec![1, 2, 3]);
}
```

`$( v.push($x); )*` 会对每个匹配的 `$x` 展开一次 `push` 调用——这正是标准库 `vec!` 宏的核心思路。

## 实用示例：调试打印

```rust
macro_rules! dbg_print {
    ($($val:expr),+) => {
        $( println!("{} = {:?}", stringify!($val), $val); )+
    };
}

fn main() {
    let x = 42;
    let name = "Rust";
    dbg_print!(x, name);
}
```

## 过程宏简介

过程宏（Procedural Macro）是 Rust 1.15+ 引入的高级宏，以 crate 形式编写，分为三类：

| 类型 | 属性 | 用途 |
|------|------|------|
| 派生宏 | `#[derive(MyTrait)]` | 自动实现 trait，如 `serde` 的 `Serialize` |
| 属性宏 | `#[my_attr]` | 修饰项，如 `#[tokio::main]` |
| 函数式宏 | `my_macro!(...)` | 类似声明宏，但可访问完整 TokenStream |

过程宏 crate 必须声明：

```toml
[lib]
proc-macro = true
```

示例（派生宏骨架）：

```rust
use proc_macro::TokenStream;

#[proc_macro_derive(HelloMacro)]
pub fn hello_macro_derive(input: TokenStream) -> TokenStream {
    // 解析 input，生成 impl 代码
    TokenStream::new()
}
```

## 宏 vs 泛型 vs 函数

| 方式 | 适用场景 |
|------|----------|
| 函数 | 运行时逻辑，类型固定或可泛化 |
| 泛型 | 编译期单态化，类型安全 |
| 声明宏 | 语法扩展、重复代码生成 |
| 过程宏 | 复杂 AST 变换、derive 实现 |

## 调试技巧

- 使用 [`cargo expand`](https://github.com/dtolnay/cargo-expand) 查看宏展开结果
- 编译错误信息会指向宏调用处，注意阅读 `note` 提示
- 优先尝试泛型/函数，确实需要语法扩展时再引入宏

## 小结

- `macro_rules!` 适合大多数场景，学习成本低
- 重复模式 `$(...)*` 是构建集合类宏的关键
- 过程宏用于 derive、属性修饰等高级场景
- 宏是「最后手段」，能用函数和泛型解决的不要滥用宏

## 参考

- [The Rust Reference - Macros](https://doc.rust-lang.org/reference/macros.html)
- [The Little Book of Rust Macros](https://veykril.github.io/tlborm/)
- [Rust Book - Macros](https://doc.rust-lang.org/book/ch19-06-macros.html)
