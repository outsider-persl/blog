---
title: "Spring Aware：Bean 如何拿到容器对象"
description: Aware 回调在 Bean 生命周期中的位置与合理用法
slug: spring-aware
date: 2026-07-11
categories:
  - Java
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Spring
  - IoC
---

## 核心问题

Bean 在构造完成后，有时需要 **容器基础设施**——ApplicationContext、BeanFactory、资源加载器等。Spring 通过 **Aware 回调接口** 在初始化阶段注入这些引用。

> 参考：[Spring Framework - Aware interfaces](https://docs.spring.io/spring-framework/reference/core/beans/factory-nature.html#beans-factory-aware)

## 生命周期中的位置

```mermaid
flowchart LR
  instantiate[实例化] --> populate[属性注入]
  populate --> aware[Aware 回调]
  aware --> init[InitializingBean / init-method]
  init --> use[Bean 可用]
```

`Aware` 回调发生在 **依赖注入之后**、**自定义 init 之前**。

## 常见 Aware 接口

| 接口 | 注入内容 | 典型用途 |
|------|----------|----------|
| `BeanNameAware` | Bean 在容器中的 name | 日志、注册中心 |
| `BeanFactoryAware` | 所属 BeanFactory | 动态 getBean（慎用） |
| `ApplicationContextAware` | ApplicationContext | 发布事件、拿环境、AOP 代理 |
| `EnvironmentAware` | Environment | 读配置 property |
| `ResourceLoaderAware` | ResourceLoader | 加载 classpath 文件 |
| `MessageSourceAware` | MessageSource | 国际化 |
| `ApplicationEventPublisherAware` | 事件发布器 | 解耦通知 |

## 示例

```java
@Component
public class MyService implements ApplicationContextAware, EnvironmentAware {

    private ApplicationContext context;
    private Environment env;

    @Override
    public void setApplicationContext(ApplicationContext ctx) {
        this.context = ctx;
    }

    @Override
    public void setEnvironment(Environment environment) {
        this.env = environment;
    }

    public void demo() {
        String profile = env.getProperty("app.name");
        context.publishEvent(new MyEvent(this));
    }
}
```

## 与 @Autowired 的区别

| | @Autowired | Aware |
|---|------------|-------|
| 注入对象 | 业务 Bean | **容器基础设施** |
| 方式 | 字段/构造器/setter | 回调接口 |
| 推荐度 | 业务依赖首选 | 仅框架集成场景 |

**反模式**：在业务代码里到处 `ApplicationContextAware.getBean()` 手动拉 Bean——破坏 IoC，难测试。优先构造器注入。

## 合理使用场景

1. **框架/中间件封装**：写 starter 时需要 Environment、ResourceLoader
2. **获取自身代理**：`AopContext.currentProxy()` 需 `@EnableAspectJAutoProxy(exposeProxy = true)`，或实现 `ApplicationContextAware` 取代理（仍不推荐在业务层）
3. **BeanPostProcessor / FactoryBean** 内部集成

## 底层怎么调用的

`AbstractAutowireCapableBeanFactory.invokeAwareMethods()` 在 `initializeBean` 里按类型判断：

```java
// 简化逻辑
if (bean instanceof BeanNameAware) ((BeanNameAware) bean).setBeanName(beanName);
if (bean instanceof BeanFactoryAware) ((BeanFactoryAware) bean).setBeanFactory(this);
if (bean instanceof ApplicationContextAware) ((ApplicationContextAware) bean).setApplicationContext(...);
```

Spring Boot 自动配置的许多组件 implements 各种 Aware。

## 现代替代

| 需求 | 更优方案 |
|------|----------|
| 读配置 | `@Value`、`@ConfigurationProperties` |
| 发布事件 | 构造器注入 `ApplicationEventPublisher` |
| 拿 Environment | 注入 `Environment` |
| 动态 Bean | `ObjectProvider<T>`、`Provider<T>` |

Aware 是 **Spring 2.x 时代** 的主流扩展点；Boot 时代优先 **构造器注入具体基础设施类型**。

---

**参考**

- [Spring - Aware interfaces](https://docs.spring.io/spring-framework/reference/core/beans/factory-nature.html#beans-factory-aware)
- [ApplicationContextAware Javadoc](https://docs.spring.io/spring-framework/docs/current/javadoc-api/org/springframework/context/ApplicationContextAware.html)
