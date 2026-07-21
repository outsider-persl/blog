---
title: "闭包：JS、Rust、Go 的设计与底层"
description: 三种语言闭包的捕获语义、内存模型与并发陷阱对比
slug: closure
date: 2023-08-15
categories:
  - 语言
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - JavaScript
  - Rust
  - Go
  - 闭包
---

## 核心问题

函数需要 **捕获外部变量** 并在 **稍后/别处** 执行——闭包就是「函数 + 其引用的环境」。

不同语言实现差异巨大：JS 是词法作用域 + GC；Rust 是捕获语义 + 所有权；Go 是逃逸到堆 + GC。

## JavaScript

**机制**：词法作用域，内部函数持有对外层变量 binding 的引用；变量存在 **闭包环境** 中，由 GC 回收。

```javascript
function makeCounter() {
  let count = 0;
  return () => ++count;
}
const inc = makeCounter();
inc(); // 1
inc(); // 2
```

**经典坑——循环 + var**：

```javascript
for (var i = 0; i < 3; i++) {
  setTimeout(() => console.log(i), 0); // 3,3,3
}
// let 块级作用域：每次迭代新 binding → 0,1,2
```

**底层（V8 概念）**：闭包对象（Context）指向 Outer Context 链；捕获变量可能在 **栈**（未逃逸）或 **堆**（逃逸分析后）。

> 参考：[MDN - Closures](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Closures)

## Rust

**机制**：闭包是实现了 `Fn` / `FnMut` / `FnOnce` 的匿名类型；编译器 **自动推断捕获方式**。

```rust
let s = String::from("hi");
let c = || println!("{}", s); // 捕获 s: FnOnce（若 s 被 move 进闭包则不可再调多次需 FnOnce）
c();
```

| Trait | 捕获 | 调用 |
|-------|------|------|
| `Fn` | 共享引用 `&T` | 多次 |
| `FnMut` | 可变引用 `&mut T` | 多次 |
| `FnOnce` | 按值 move | 至多一次 |

**设计核心**：闭包不是 GC 对象，捕获谁、怎么捕获 **编译期决定**，与所有权系统一致。

```rust
let v = vec![1, 2, 3];
let f = move || v.len(); // move 强制获取所有权
// v 此处不可用
```

`async` block 也是闭包，捕获变量跨 `.await` 点存于生成的 Future 状态机。

> 参考：[Rust Book - Closures](https://doc.rust-lang.org/book/ch13-01-closures.html)

## Go

**机制**：函数字面量引用外部变量时，变量 **逃逸到堆**，生命周期延长到闭包不可达，由 **GC** 管理。

```go
func counter() func() int {
    n := 0
    return func() int {
        n++
        return n
    }
}
```

**与 goroutine 的经典坑**：

```go
for _, v := range []int{1, 2, 3} {
    go func() {
        fmt.Println(v) // 共享 loop 变量 v，可能全打印 3
    }()
}
// Go 1.22+：loop 变量每次迭代新实例，行为已修正
// 旧版本：传参 go func(x int) { ... }(v)
```

**底层**：编译器逃逸分析（`-gcflags=-m`）；闭包结构体含函数指针 + 捕获变量指针。

> 参考：[Go spec - Function literals](https://go.dev/ref/spec#Function_literals)

## 对比

| | JS | Rust | Go |
|---|----|----|-----|
| 捕获语义 | 隐式引用 | move/borrow 显式推断 | 隐式，变量逃逸堆 |
| 内存 | GC | 所有权/RAII | GC |
| 并发注意 | 共享闭包变量竞态 | Send/Sync 约束 | 循环变量、共享捕获 |
| 性能 | 优化依赖引擎 | 零成本抽象 | 小闭包可栈分配，捕获则堆 |

## 使用建议

- **JS**：`let` 块级作用域；避免闭包无意共享可变状态
- **Rust**：需要 `move` 时用 `move`；跨线程闭包需 `Send`
- **Go**：1.22 前 loop 闭包传参；注意 goroutine 捕获同一变量

---

**参考**

- [MDN Closures](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Closures)
- [Rust Book - Closures](https://doc.rust-lang.org/book/ch13-01-closures.html)
- [Go Spec - Function literals](https://go.dev/ref/spec#Function_literals)
