---
title: "Vue 生命周期：在什么时候做什么事"
description: Vue 3 Composition API 生命周期钩子与常见误用
slug: vue-lifecycle
date: 2023-04-22
categories:
  - 前端
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Vue
  - 前端
---

## 核心问题

组件从创建到销毁会经历一系列阶段。生命周期钩子让你在 **正确的时机** 做 DOM 无关/有关的操作，避免内存泄漏和状态错乱。

本文基于 **Vue 3 Composition API**；Options API 钩子名一一对应。

> 参考：[Vue 3 - Lifecycle Hooks](https://vuejs.org/guide/essentials/lifecycle.html)

## 阶段概览

```mermaid
flowchart TD
  setup[setup] --> mount[onBeforeMount]
  mount --> mounted[onMounted]
  mounted --> update[onBeforeUpdate]
  update --> updated[onUpdated]
  updated --> update
  mounted --> unmount[onBeforeUnmount]
  unmount --> unmounted[onUnmounted]
```

| 钩子 | DOM | 典型用途 |
|------|-----|----------|
| **setup** | 未挂载 | 初始化 state、composables、不含 DOM 的逻辑 |
| **onBeforeMount** | 即将挂载 | 极少用，SSR 需注意 |
| **onMounted** | 已挂载 | 请求数据、初始化第三方 DOM 库、addEventListener |
| **onBeforeUpdate** | 更新前 | 读取更新前 DOM 状态（少见） |
| **onUpdated** | 更新后 | 依赖 DOM 尺寸的回调（优先 watch + nextTick） |
| **onBeforeUnmount** | 卸载前 | 清理定时器、取消订阅、解绑事件 |
| **onUnmounted** | 已卸载 | 最终清理 |

## 该做什么、不该做什么

### onMounted

```javascript
import { onMounted, ref } from 'vue'

const chartRef = ref(null)
onMounted(async () => {
  const data = await fetchChartData()
  initChart(chartRef.value, data) // 需要真实 DOM
})
```

**适合**：API 请求（也可在 setup 里直接 await，见 Suspense）、ECharts/Mapbox、测量 DOM。

### onBeforeUnmount

```javascript
let timer
onMounted(() => { timer = setInterval(tick, 1000) })
onBeforeUnmount(() => clearInterval(timer))
```

**必须做**：清 timer、WebSocket、`IntersectionObserver`、全局事件监听。否则路由切换后泄漏。

### setup vs mounted 请求数据

- **setup 中请求**：更早发起，配合 `Suspense` 体验更好
- **onMounted 请求**：确保只在客户端（SSR  hydration 场景常用）

```javascript
// SSR 客户端专用
onMounted(() => {
  if (import.meta.client) loadClientOnlyLib()
})
```

## keep-alive 额外钩子

`<KeepAlive>` 缓存组件时不触发 unmount，改用：

- `onActivated`：从缓存切回
- `onDeactivated`：切走被缓存

适合列表-详情来回切换保留滚动位置。

## 与 watch 的配合

DOM 更新 **异步批量**，读 DOM 用 `nextTick`：

```javascript
watch(filter, async () => {
  await nextTick()
  // 此时 DOM 已反映 filter 变化
})
```

> 参考：[Vue - nextTick](https://vuejs.org/api/general.html#nexttick)

## 常见错误

| 错误 | 后果 |
|------|------|
| 在 setup 顶层访问 DOM | `ref.value` 为 null |
| 忘记 onBeforeUnmount 清理 | 内存泄漏、重复请求 |
| 在 updated 里改 state | 无限更新循环 |
| 把大量业务全塞 mounted | 难以测试，应抽 composable |

## Options API 对照

| Composition | Options |
|-------------|---------|
| setup | beforeCreate / created（逻辑迁移） |
| onMounted | mounted |
| onUpdated | updated |
| onBeforeUnmount | beforeUnmount |
| onUnmounted | unmounted |

---

**参考**

- [Vue 3 Lifecycle](https://vuejs.org/guide/essentials/lifecycle.html)
- [KeepAlive](https://vuejs.org/guide/built-ins/keep-alive.html)
