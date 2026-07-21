---
title: "Java 字节码增强：ASM 与 CGLIB"
description: ASM 字节码操作与 CGLIB 子类代理，Spring AOP 的底层选型
slug: java-bytecode
date: 2022-12-06
categories:
  - Java
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Java
  - ASM
  - CGLIB
  - 字节码
---

## 核心问题

Spring AOP、Mock、链路追踪需要在 **不修改源码** 的情况下插入逻辑。Java 有两条路：

1. **JDK 动态代理**：基于接口，运行时生成 `$Proxy`
2. **字节码增强**：直接改 class 字节码，可代理类、可改方法体

ASM 和 CGLIB 走第二条路，是 Spring、MyBatis、 Mockito 等的基础设施。

## JVM 字节码简要

`.class` 文件是 JVM 指令序列（load/store/invoke 等），由 **ClassLoader** 加载后 **Verifier** 校验，**Interpreter/JIT** 执行。

字节码增强 = 在 **类加载前/加载时** 用工具生成或改写 `.class`，再交给 JVM。

> 参考：[JVM Specification - Chapter 4 The class File Format](https://docs.oracle.com/javase/specs/jvms/se21/html/jvms-4.html)

## ASM

**定位**：底层字节码操作库，直接读写 class 文件格式。

|  API  | 特点 |
|-------|------|
| **Core API** | 事件驱动（ClassVisitor），内存占用小 |
| **Tree API** | 指令树结构，易分析/transform |

典型用途：

- 方法入口/出口插桩（监控、耗时）
- 生成适配器类（如 Mockito inline mock）
- Kotlin/Scala 编译器后端之一

```java
// 概念示意：MethodVisitor 在 RETURN 前插入日志
@Override
public void visitInsn(int opcode) {
    if (opcode >= IRETURN && opcode <= RETURN) {
        mv.visitFieldInsn(GETSTATIC, "java/lang/System", "out", "Ljava/io/PrintStream;");
        mv.visitLdcInsn("method exit");
        mv.visitMethodInsn(INVOKEVIRTUAL, "java/io/PrintStream", "println", "(Ljava/lang/String;)V", false);
    }
    super.visitInsn(opcode);
}
```

> 参考：[ASM User Guide](https://asm.ow2.io/)

**优点**：精确、轻量、无额外依赖  
**缺点**：API 陡峭，手写复杂

## CGLIB

**定位**：基于 ASM 的 **高层** 字节码生成库，通过 **继承** 目标类生成子类，覆写非 final 方法。

```java
Enhancer enhancer = new Enhancer();
enhancer.setSuperclass(UserService.class);
enhancer.setCallback((MethodInterceptor) (obj, method, args, proxy) -> {
    System.out.println("before");
    return method.invoke(obj, args); // 注意：应调用 super 逻辑，实际用 methodProxy.invokeSuper
});
UserService proxy = (UserService) enhancer.create();
```

Spring `@Cacheable`、`@Transactional` 在 **无接口** 的 class 上常用 CGLIB 子类代理。

| | JDK Proxy | CGLIB |
|---|-----------|-------|
| 方式 | 接口 + 反射 | 继承 + 字节码 |
| 要求 | 目标实现接口 | 非 final class/method |
| 性能 | 反射调用（可优化） | 生成方法直调，通常更快 |

> 参考：[Spring AOP - Proxying mechanisms](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html)

**注意**：Spring Boot 2.x 起默认 **cglib-free** 场景仍优先 JDK proxy（有接口时）；无接口用 `proxyTargetClass=true` 强制 CGLIB。

## 典型链路（Spring 事务）

```
@Transactional 方法调用
    → AOP 拦截器链
    → 代理对象（JDK 或 CGLIB）
    → TransactionInterceptor 开/提交/回滚
    → 目标 Bean 方法
```

类本身无接口 → CGLIB 生成 `UserService$$EnhancerBySpringCGLIB$$...` 子类，覆写 `@Transactional` 方法，在子类方法里先开启事务再 `super.xxx()`。

## 选型建议

| 场景 | 选择 |
|------|------|
| 只需代理接口 | JDK Proxy 足够 |
| 代理 concrete class | CGLIB / ByteBuddy |
| 框架级字节码工具 | ASM（底层）/ Byte Buddy（更易用，Mockito 4+ 默认） |
| Java 21+ 虚拟线程 | 增强逻辑不变，注意 ThreadLocal 与 pin 问题 |

## 限制

- **final** 类/方法无法 CGLIB 覆写
- Java Module System 可能限制深层反射
- 调试栈里出现 `$$EnhancerByCGLIB$$` 属正常

---

**参考**

- [ASM](https://asm.ow2.io/)
- [Spring - Proxying mechanisms](https://docs.spring.io/spring-framework/reference/core/aop/proxying.html)
- [Byte Buddy](https://bytebuddy.net/)（现代 CGLIB 替代方案）
