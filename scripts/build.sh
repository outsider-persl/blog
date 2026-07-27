#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "构建生产版本..."
hugo mod tidy
hugo --gc --minify --buildFuture

echo ""
echo "构建完成，输出目录: public/"
echo "可用任意静态文件服务器预览，例如:"
echo "  cd public && python3 -m http.server 8080"
