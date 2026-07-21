#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

check_cmd() {
    if ! command -v "$1" &>/dev/null; then
        error "未找到 $1。请先安装后再运行本脚本。"
    fi
}

check_hugo_extended() {
    local version
    version="$(hugo version 2>&1)"
    if [[ "$version" != *"extended"* ]]; then
        error "需要 Hugo Extended 版本，当前输出: $version

macOS 安装: brew install hugo
验证: hugo version  # 输出须含 extended"
    fi
    info "Hugo: $version"
}

info "=== 检查前置依赖 ==="
check_cmd git
check_cmd go
check_cmd hugo
check_hugo_extended

info "Go: $(go version)"
info "Git: $(git --version)"

info "=== 下载 Hugo Module 依赖 ==="
hugo mod tidy

info "=== 验证构建 ==="
hugo --gc --minify

info "=== 初始化完成 ==="
info "运行 ./scripts/dev.sh 启动本地预览"
