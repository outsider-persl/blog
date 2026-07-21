# outsider's blog

基于 [Hugo](https://gohugo.io/) + [Hextra](https://imfing.github.io/hextra/) 构建的技术博客，部署于 GitHub Pages。

- **在线地址**：https://outsider-persl.github.io/blog/
- **源码仓库**：https://github.com/outsider-persl/blog

---

## 目录

- [前置依赖](#前置依赖)
- [快速开始](#快速开始)
- [目录说明](#目录说明)
- [写作指南](#写作指南)
- [配置指南](#配置指南)
- [脚本速查](#脚本速查)
- [更新主题](#更新主题)
- [上传 GitHub 并部署](#上传-github-并部署)
- [日常维护流程](#日常维护流程)
- [常见问题](#常见问题)

---

## 前置依赖

本项目需要以下三个工具：

| 工具 | 用途 | 最低要求 |
|------|------|----------|
| [Hugo Extended](https://gohugo.io/installation/) | 静态站点生成（Hextra 需要 extended 版处理 SCSS） | 0.156+ |
| [Go](https://go.dev/dl/) | Hugo Module 下载主题依赖 | 1.21+ |
| [Git](https://git-scm.com/) | 版本管理与 CI 构建 | 任意较新版本 |

### macOS 安装

```bash
brew install hugo go git
```

### Linux (Debian/Ubuntu)

```bash
# Go
sudo apt install golang-go git

# Hugo Extended（发行版包可能过旧，建议从 GitHub Releases 安装）
# https://github.com/gohugoio/hugo/releases
wget https://github.com/gohugoio/hugo/releases/download/v0.164.0/hugo_extended_0.164.0_linux-amd64.deb
sudo dpkg -i hugo_extended_0.164.0_linux-amd64.deb
```

### Windows

```powershell
winget install Hugo.Hugo.Extended GoLang.Go Git.Git
```

### 验证安装

```bash
hugo version    # 输出须含 "extended"，例如: hugo v0.164.0+extended ...
go version      # 例如: go version go1.26.4 ...
git --version
```

> **注意**：如果 `hugo version` 输出不含 `extended`，Hextra 主题将无法正确编译样式，构建会报错。

---

## 快速开始

```bash
# 1. 克隆仓库
git clone https://github.com/outsider-persl/blog.git
cd blog

# 2. 首次初始化（检查依赖 + 下载主题 + 验证构建）
./scripts/setup.sh

# 3. 启动本地预览（含草稿）
./scripts/dev.sh
```

浏览器打开 http://localhost:1313/blog/ 即可预览（注意末尾的 `/blog/`，因为站点部署在 GitHub Pages 子路径下）。

如需局域网访问（手机/其他设备）：

```bash
BIND=0.0.0.0 ./scripts/dev.sh
```

---

## 目录说明

```
blog/
├── hugo.yaml                 # 站点主配置（菜单、主题参数、baseURL 等）
├── go.mod / go.sum           # Hugo Module 依赖（Hextra 主题版本锁定）
├── content/                  # ★ 所有文章内容在这里
│   ├── _index.md             #   首页
│   ├── about.md              #   关于页
│   └── blog/                 #   博客文章目录
│       ├── _index.md         #   博客列表页
│       ├── rust-macro/       #   单篇文章（page bundle）
│       │   └── index.md
│       └── go-gmp/
│           └── index.md
├── static/                   # 全局静态资源（favicon、全局图片等）
├── archetypes/               # 新建内容时的模板
│   └── blog.md
├── scripts/                  # 自动化脚本
│   ├── setup.sh              #   首次初始化
│   ├── dev.sh                #   本地开发服务器
│   ├── build.sh              #   生产构建
│   ├── update-theme.sh       #   更新 Hextra 主题
│   └── new-post.sh           #   快速创建新文章
├── .github/workflows/        # GitHub Actions CI/CD
│   └── deploy.yaml           #   自动构建并部署到 GitHub Pages
└── public/                   # 构建输出（git 忽略，不提交）
```

---

## 写作指南

### 创建新文章

**方式一：使用脚本（推荐）**

```bash
./scripts/new-post.sh my-topic "文章标题"
# 生成 content/blog/my-topic/index.md（草稿状态）
```

**方式二：手动创建**

```bash
mkdir -p content/blog/my-topic
touch content/blog/my-topic/index.md
```

### Front Matter 字段

每篇文章开头需要 YAML front matter：

```yaml
---
title: "文章标题"
date: 2026-07-21          # 发布日期
draft: true               # true = 草稿，false 或删除 = 正式发布
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags:
  - Rust
  - Go
---
```

| 字段 | 必填 | 说明 |
|------|------|------|
| `title` | 是 | 文章标题 |
| `date` | 是 | 发布日期，影响排序 |
| `draft` | 否 | `true` 时仅在 `-D` 模式下可见 |
| `authors` | 否 | 作者信息，显示在文章头部 |
| `tags` | 否 | 标签，显示在文章底部 |

### 发布草稿

1. 编辑 `content/blog/<slug>/index.md`
2. 删除 `draft: true` 或改为 `draft: false`
3. 本地预览确认：`./scripts/dev.sh`
4. 提交并推送（见[日常维护流程](#日常维护流程)）

### 插入图片

**文章配图（推荐 page bundle 方式）**

```
content/blog/my-post/
├── index.md
└── screenshot.png    # 与 index.md 同级
```

Markdown 中引用：

```markdown
![截图](screenshot.png)
```

**全局图片（多篇文章共用）**

放在 `static/images/` 下，引用时使用绝对路径：

```markdown
![Logo](/images/logo.png)
```

### Markdown 增强

Hextra 支持：

- **代码高亮**：用 ` ```语言 ` 围栏代码块
- **Mermaid 图表**：用 ` ```mermaid ` 代码块
- **数学公式**：行内 `$...$`，块级 `$$...$$`
- **Shortcode**：如 `{{< cards >}}`、`{{< card >}}` 等，详见 [Hextra 文档](https://imfing.github.io/hextra/docs/guide/shortcodes/)

---

## 配置指南

所有站点配置在 [`hugo.yaml`](hugo.yaml) 中。

### 修改站点标题和 URL

```yaml
baseURL: https://outsider-persl.github.io/blog/   # 部署 URL，末尾须带 /
title: outsider's blog
languageCode: zh-cn
copyright: outsider
```

> 如果改用自定义域名，修改 `baseURL` 为 `https://yourdomain.com/`，并在 GitHub 仓库 Settings → Pages 中配置 Custom domain。

### 修改导航菜单

```yaml
menu:
  main:
    - name: Blog
      pageRef: /blog       # 站内页面链接
      weight: 1            # 越小越靠前
    - name: About
      pageRef: /about
      weight: 2
    - name: GitHub
      url: https://github.com/outsider-persl/blog  # 站外链接
      weight: 4
      params:
        icon: github       # 仅显示图标
```

### 修改页脚和编辑链接

```yaml
params:
  footer:
    displayCopyright: true
    displayPoweredBy: true
  editURL:
    enable: true
    base: https://github.com/outsider-persl/blog/edit/main/content
```

---

## 脚本速查

| 脚本 | 命令 | 说明 |
|------|------|------|
| 初始化 | `./scripts/setup.sh` | 检查依赖、下载主题、验证构建 |
| 开发 | `./scripts/dev.sh` | 启动本地服务器（含草稿），默认 http://127.0.0.1:1313 |
| 构建 | `./scripts/build.sh` | 生产构建，输出到 `public/` |
| 更新主题 | `./scripts/update-theme.sh` | 更新 Hextra 到最新版本 |
| 新文章 | `./scripts/new-post.sh <slug> [title]` | 创建草稿文章 |

环境变量：

```bash
PORT=8080 ./scripts/dev.sh          # 自定义端口
BIND=0.0.0.0 ./scripts/dev.sh       # 允许局域网访问
```

---

## 更新主题

Hextra 通过 Hugo Module 管理，更新命令：

```bash
./scripts/update-theme.sh
```

或手动：

```bash
hugo mod get -u github.com/imfing/hextra
hugo mod tidy
./scripts/build.sh   # 验证构建
```

更新后如果构建失败，查看 [Hextra Release Notes](https://github.com/imfing/hextra/releases) 是否有 breaking changes。

---

## 上传 GitHub 并部署

### 首次上传

```bash
# 1. 在 GitHub 创建空仓库 outsider-persl/blog（不要勾选 README）

# 2. 本地初始化 Git 并推送
cd ~/workspaces/blog
git init
git add .
git commit -m "init: Hugo + Hextra blog"
git branch -M main
git remote add origin git@github.com:outsider-persl/blog.git
git push -u origin main
```

### 启用 GitHub Pages

1. 打开仓库 **Settings → Pages**
2. **Source** 选择 **GitHub Actions**（不是 Deploy from a branch）
3. 首次 push 后，Actions 会自动触发构建
4. 构建完成后访问 https://outsider-persl.github.io/blog/

### 部署流程

```
git push main
    ↓
GitHub Actions 触发 (.github/workflows/deploy.yaml)
    ↓
安装 Hugo Extended + Go
    ↓
hugo mod tidy && hugo --minify
    ↓
deploy-pages → GitHub Pages
```

可在仓库 **Actions** 标签页查看构建日志。

---

## 日常维护流程

```
1. 创建/编辑文章
   ./scripts/new-post.sh my-topic "标题"
   编辑 content/blog/my-topic/index.md

2. 本地预览
   ./scripts/dev.sh
   浏览器打开 http://localhost:1313/blog/blog/my-topic/

3. 确认无误后发布
   删除 front matter 中的 draft: true

4. 提交并推送
   git add content/blog/my-topic/
   git commit -m "post: 添加 my-topic 文章"
   git push

5. 等待 GitHub Actions 自动部署（约 1-2 分钟）
   访问 https://outsider-persl.github.io/blog/blog/my-topic/
```

### 修改站点配置

```bash
# 编辑 hugo.yaml 后
./scripts/dev.sh          # 本地预览
git add hugo.yaml
git commit -m "config: 更新菜单"
git push
```

### 定期维护

- **更新主题**：每月或每季度运行 `./scripts/update-theme.sh`
- **更新 Hugo**：`brew upgrade hugo`，然后 `./scripts/build.sh` 验证
- **检查 Actions 日志**：确保 CI 构建正常

---

## 常见问题

### 构建报错 "found incompatible module"

Hextra 需要 Hugo Extended。确认：

```bash
hugo version   # 须含 extended
```

如不含，重新安装 Extended 版：

```bash
brew install hugo   # macOS Homebrew 默认是 extended
```

### CSS/样式 404，页面无样式

`baseURL` 配置不正确。GitHub Pages 项目站点地址为 `https://<user>.github.io/<repo>/`，`baseURL` 末尾必须带 `/`：

```yaml
baseURL: https://outsider-persl.github.io/blog/
```

本地开发时 Hugo 会自动处理，但生产构建依赖此配置。

### 本地或线上文章链接 404

本项目仓库名为 `blog`，文章目录也是 `content/blog/`，因此文章实际 URL 为：

```
https://outsider-persl.github.io/blog/blog/<slug>/
```

本地对应：

```
http://localhost:1313/blog/blog/<slug>/
```

首页卡片等站内链接请使用**相对路径**（如 `blog/rust-macro/`），不要用 `/blog/rust-macro/`（会少一层路径导致 404）。

本地开发请访问 `http://localhost:1313/blog/`，直接打开 `http://localhost:1313/` 会 404。

### `hugo mod tidy` 下载失败

检查网络是否能访问 GitHub。可设置 Go 代理：

```bash
go env -w GOPROXY=https://goproxy.cn,direct
hugo mod tidy
```

### 草稿文章看不到

开发模式下需要 `-D` 参数（`dev.sh` 已包含）。生产构建不包含草稿，需删除 `draft: true` 后重新构建。

### GitHub Actions 构建失败

1. 检查 Actions 日志中的具体错误
2. 确认仓库 Settings → Pages → Source 为 **GitHub Actions**
3. 确认 `go.mod` 和 `go.sum` 已提交
4. 本地运行 `./scripts/setup.sh` 验证能否构建

### 如何切换到根域名部署

若希望站点部署在 `https://outsider-persl.github.io/`（无 `/blog/` 后缀）：

1. 将仓库重命名为 `outsider-persl.github.io`
2. 修改 `hugo.yaml` 中 `baseURL: https://outsider-persl.github.io/`
3. 重新 push，Actions 会自动部署到根路径

---

## 参考链接

- [Hugo 官方文档](https://gohugo.io/documentation/)
- [Hextra 主题文档](https://imfing.github.io/hextra/docs/)
- [Hextra GitHub](https://github.com/imfing/hextra)
- [GitHub Pages 文档](https://docs.github.com/en/pages)
