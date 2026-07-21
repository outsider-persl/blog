---
title: "Go 大数运算：math/big 与 GMP"
date: 2026-07-20
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Go
  - math/big
  - 大数运算
---

Go 原生整数类型（`int64` 等）有固定位宽限制。当需要任意精度运算时，标准库 `math/big` 提供了纯 Go 实现的大数支持。

## 为什么需要大数

```go
package main

import "fmt"

func main() {
    var a int64 = 9223372036854775807 // int64 最大值
    fmt.Println(a + 1)                // 溢出：-9223372036854775808
}
```

常见使用场景：

- **密码学**：RSA、椭圆曲线等大整数模幂运算
- **金融计算**：高精度小数，避免浮点误差
- **组合数学**：阶乘、斐波那契第 N 项（N 很大时）
- **科学计算**：超出 64 位范围的整数

## math/big 三种类型

| 类型 | 用途 |
|------|------|
| `big.Int` | 任意精度整数 |
| `big.Rat` | 任意精度有理数（分数） |
| `big.Float` | 任意精度浮点数 |

### big.Int 基础

```go
package main

import (
    "fmt"
    "math/big"
)

func main() {
    a := new(big.Int)
    a.SetString("9223372036854775807", 10)

    b := big.NewInt(1)
    result := new(big.Int).Add(a, b)

    fmt.Println(result) // 9223372036854775808
}
```

常用方法：

```go
x := big.NewInt(10)
y := big.NewInt(3)

sum  := new(big.Int).Add(x, y)    // 13
diff := new(big.Int).Sub(x, y)    // 7
prod := new(big.Int).Mul(x, y)    // 30
quot := new(big.Int).Quo(x, y)    // 3
rem  := new(big.Int).Mod(x, y)    // 1

// 幂运算
pow := new(big.Int).Exp(big.NewInt(2), big.NewInt(100), nil)
fmt.Println(pow) // 2^100
```

### big.Rat 有理数

适合需要精确分数表示的场景：

```go
package main

import (
    "fmt"
    "math/big"
)

func main() {
    a := big.NewRat(1, 3) // 1/3
    b := big.NewRat(1, 6) // 1/6

    sum := new(big.Rat).Add(a, b)
    fmt.Println(sum.FloatString(4)) // 0.5000
}
```

### big.Float 高精度浮点

```go
package main

import (
    "fmt"
    "math/big"
)

func main() {
    f := new(big.Float).SetPrec(256) // 256 位精度
    f.SetString("3.141592653589793238462643383279")

    pi := new(big.Float).Mul(f, big.NewFloat(2))
    fmt.Println(pi.Text('f', 20))
}
```

## 与 int64 对比

| 特性 | int64 | big.Int |
|------|-------|---------|
| 范围 | ±2^63-1 | 仅受内存限制 |
| 性能 | 极快（单条 CPU 指令） | 较慢（堆分配 + 算法） |
| 零值 | 可用 | 需 `new()` 或 `Set*` 初始化 |
| 不可变语义 | 值类型 | 方法修改 receiver，也提供 `new(T).Op(x,y)` 链式风格 |

**原则**：只在确实需要超出 64 位范围时使用 `big.Int`，否则原生类型更高效。

## 实用示例：大阶乘

```go
package main

import (
    "fmt"
    "math/big"
)

func factorial(n int64) *big.Int {
    result := big.NewInt(1)
    for i := int64(2); i <= n; i++ {
        result.Mul(result, big.NewInt(i))
    }
    return result
}

func main() {
    fmt.Println(factorial(100))
    // 933262154439441526816992388562667004907159682643816214685929638952175999932495971547169477...
}
```

## 实用示例：斐波那契

```go
package main

import (
    "fmt"
    "math/big"
)

func fib(n int) *big.Int {
    if n <= 1 {
        return big.NewInt(int64(n))
    }
    a, b := big.NewInt(0), big.NewInt(1)
    for i := 2; i <= n; i++ {
        a, b = b, new(big.Int).Add(a, b)
    }
    return b
}

func main() {
    fmt.Println(fib(1000)) // 第 1000 个斐波那契数
}
```

## 与 GNU GMP 的关系

[GNU MP (GMP)](https://gmplib.org/) 是 C 语言编写的高性能任意精度算术库，被 GCC、PARI 等广泛使用。

Go 标准库 **`math/big` 不依赖 GMP**，是完全用 Go 实现的。两者对比：

| | math/big | GNU GMP (via cgo) |
|---|----------|-------------------|
| 依赖 | 纯 Go，无 CGO | 需要 C 编译器和 GMP 库 |
| 交叉编译 | 简单 | 复杂 |
| 性能 | 良好 | 通常更快（高度优化的 C 汇编） |
| 适用 | 绝大多数 Go 项目 | 极端性能需求的密码学/科学计算 |

若需要 GMP 级别的性能，可使用第三方绑定如 [`github.com/ncw/gmp`](https://github.com/ncw/gmp)，但需要开启 CGO：

```go
// 需要 CGO_ENABLED=1 且系统安装 libgmp
// import "github.com/ncw/gmp"
```

对大多数 Go 应用，`math/big` 已经足够。

## 并发注意事项

`big.Int` 等类型的方法会修改 receiver，**不是并发安全的**。多个 goroutine 共享同一个 `*big.Int` 时需要加锁，或为每个 goroutine 分配独立实例。

```go
// 安全：每个 goroutine 使用自己的变量
result := new(big.Int).Mul(big.NewInt(a), big.NewInt(b))
```

## 小结

- `math/big` 提供 `Int`、`Rat`、`Float` 三种任意精度类型
- 适合密码学、大整数、高精度小数等场景
- 性能低于原生类型，仅在必要时使用
- 纯 Go 实现，无需 CGO；GMP 绑定适合极端性能需求

## 参考

- [Go math/big 官方文档](https://pkg.go.dev/math/big)
- [GNU GMP 官网](https://gmplib.org/)
- [Effective Go - 大数](https://go.dev/doc/effective_go#big)
