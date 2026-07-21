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

本地地址：http://localhost:1313/blog/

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
date: 2026-07-21
tags: [Rust, Go]
---
```

配图放在文章目录下，与 `index.md` 同级，Markdown 中直接引用文件名即可。

## 本地预览

```bash
./scripts/dev.sh
```

- 首页：http://localhost:1313/blog/
- 文章：http://localhost:1313/blog/blog/\<slug>/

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

**文章 URL 有两层 `/blog/blog/`**：仓库名与内容目录都叫 `blog`，属正常现象；站内链接请用相对路径，如 `blog/my-topic/`。

**构建失败**：确认 Hugo 为 Extended 版，本地先运行 `./scripts/setup.sh` 排查。
