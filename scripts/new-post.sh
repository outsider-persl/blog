#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
    echo "用法: $0 <slug> [title]"
    echo ""
    echo "示例:"
    echo "  $0 my-first-post"
    echo "  $0 rust-ownership \"Rust 所有权模型\""
    echo ""
    echo "将在 content/blog/<slug>/index.md 创建草稿文章。"
    exit 1
}

[[ $# -lt 1 ]] && usage

SLUG="$1"
TITLE="${2:-$(echo "$SLUG" | tr '-' ' ' | awk '{for(i=1;i<=NF;i++) $i=toupper(substr($i,1,1)) substr($i,2)} 1')}"
DATE="$(date +%Y-%m-%d)"
POST_DIR="content/blog/${SLUG}"
POST_FILE="${POST_DIR}/index.md"

if [[ -e "$POST_FILE" ]]; then
    echo "错误: 文件已存在: $POST_FILE"
    exit 1
fi

mkdir -p "$POST_DIR"

cat > "$POST_FILE" <<EOF
---
title: "${TITLE}"
date: ${DATE}
draft: true
authors:
  - name: outsider
    link: https://github.com/outsider-persl
tags: []
---

在此开始写作...

EOF

echo "已创建草稿: $POST_FILE"
echo "编辑完成后，删除 front matter 中的 draft: true 即可发布。"
