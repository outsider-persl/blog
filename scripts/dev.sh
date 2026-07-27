#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PORT="${PORT:-1313}"
BIND="${BIND:-127.0.0.1}"

echo "启动 Hugo 开发服务器..."
echo "  地址: http://${BIND}:${PORT}/blog/"
echo "  文章: http://${BIND}:${PORT}/blog/<slug>/"
echo "  示例: http://${BIND}:${PORT}/blog/rust-macro/"
echo "  按 Ctrl+C 停止"
echo ""

hugo mod tidy
hugo server \
    --buildDrafts \
    --buildFuture \
    --disableFastRender \
    --bind "$BIND" \
    --port "$PORT"
