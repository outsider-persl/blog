# outsider's blog

个人技术博客，基于 [Hugo](https://gohugo.io/) + [Hextra](https://imfing.github.io/hextra/) 主题，通过 GitHub Actions 部署到 GitHub Pages。

- 在线访问：https://outsider-persl.github.io/blog/
- 源码：https://github.com/outsider-persl/blog

## 前置依赖

需要 **Hugo Extended**、Go、Git：

```bash
brew install hugo go git
hugo version   # 须含 extended
```

## 快速上手

```bash
git clone https://github.com/outsider-persl/blog.git
cd blog
./scripts/setup.sh    # 首次：检查依赖、下载主题
./scripts/dev.sh      # 本地预览
```

本地地址：http://localhost:1313/blog/（文章如 `/blog/rust-macro/`）

## 目录

| 路径 | 说明 |
|------|------|
| `hugo.yaml` | 站点配置（标题、URL、菜单等） |
| `content/` | 页面与文章 |
| `content/blog/` | 博客文章 |
| `static/` | 全局静态资源 |
| `scripts/` | 常用脚本 |

## 配置

编辑 [`hugo.yaml`](hugo.yaml)：

```yaml
baseURL: https://outsider-persl.github.io/blog/   # 末尾须带 /
title: outsider's blog
```

菜单、页脚等也在此文件中修改，保存后运行 `./scripts/dev.sh` 预览效果。

## 写文章

```bash
./scripts/new-post.sh my-topic "文章标题"
# 生成 content/blog/my-topic/index.md（草稿）
```

编辑文件，确认 front matter 至少包含 `title` 和 `date`。发布前删除 `draft: true`。

```yaml
---
title: "文章标题"
description: "一句话摘要"
slug: my-topic
date: 2026-07-21
tags: [Rust, Go]
categories: [语言]
---
```

### 文章封面（列表 / 首页展示）

每篇文章目录下放封面图，**固定命名** `cover.svg` 或 `cover.png`（与 `index.md` 同级）：

```
content/blog/my-topic/
├── index.md
└── cover.svg    # 56×56 展示，建议方形 SVG/PNG
```

站点会自动在首页「最近三篇」和 Blog 列表页读取该文件，**无需**在 front matter 里额外配置。若使用其他文件名，可在 front matter 指定：

```yaml
cover: my-icon.png
```

**推荐图标来源**（SVG，深色主题友好）：

```bash
# Simple Icons（技术栈 logo）
curl -sL "https://cdn.simpleicons.org/rust/DEA584" -o content/blog/my-topic/cover.svg
curl -sL "https://cdn.simpleicons.org/go/00ADD8" -o content/blog/my-topic/cover.svg
curl -sL "https://cdn.simpleicons.org/vuedotjs/4FC08D" -o content/blog/my-topic/cover.svg
```

也可自行绘制 SVG，或把 PNG 放入同目录。更换封面后 `./scripts/dev.sh` 预览即可。

**站点头像**：替换 `static/images/avatar.png`（首页与 About 共用）。

### 标签筛选

- Blog 页顶部有标签栏，点击跳转到对应标签下的文章列表
- 导航栏 **Tags** 可浏览全部标签
- 文章 front matter 的 `tags` 字段决定归属，例如 `tags: [Rust, Macro]`

### 正文配图

Markdown 中引用同目录图片：`![说明](diagram.png)`

## 本地预览

```bash
./scripts/dev.sh
```

- 首页：http://localhost:1313/blog/
- 文章：http://localhost:1313/blog/\<slug>/
- 标签：http://localhost:1313/blog/tags/rust/

`dev.sh` 会包含草稿；确认无误后去掉 `draft: true` 再部署。

## 部署

推送到 `main` 分支后，GitHub Actions 自动构建并发布：

```bash
git add .
git commit -m "post: 新文章"
git push
```

仓库 **Settings → Pages → Source** 须为 **GitHub Actions**。部署完成后在 Actions 页查看状态，约 1–2 分钟生效。

## 脚本

| 脚本 | 用途 |
|------|------|
| `setup.sh` | 首次初始化 |
| `dev.sh` | 本地预览 |
| `build.sh` | 生产构建（输出到 `public/`） |
| `new-post.sh <slug> [title]` | 创建文章草稿 |
| `update-theme.sh` | 更新 Hextra 主题 |

## 常见问题

**样式丢失 / 链接 404**：检查 `baseURL` 是否与 GitHub Pages 地址一致（含末尾 `/`）。

**本地根路径 404**：请访问 `http://localhost:1313/blog/`，不要直接打开 `http://localhost:1313/`。

**构建失败**：确认 Hugo 为 Extended 版，本地先运行 `./scripts/setup.sh` 排查。
