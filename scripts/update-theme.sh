#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "更新 Hextra 主题到最新版本..."
hugo mod get -u github.com/imfing/hextra
hugo mod tidy

echo ""
echo "主题更新完成。建议运行 ./scripts/build.sh 验证构建是否正常。"
