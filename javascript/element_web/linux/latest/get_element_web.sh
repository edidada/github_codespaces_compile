#!/usr/bin/env bash
# Element Web（element-hq/element-web）Linux x86_64 源码构建。
# Element Web 是 Matrix 协议的官方 Web 客户端，pnpm workspace monorepo，
# 主应用位于 apps/web（React + TypeScript + webpack/nx）。动态解析最新稳定
# tag（vX.Y.Z），浅克隆源码后按上游 CI 流程执行 scripts/layered.sh
#（安装依赖并链接匹配的 matrix-js-sdk develop 构建产物），复制 develop
# 默认 config.json，再以 CI_PACKAGE=true、VERSION=<git tag> 运行 pnpm run build。
# 冒烟：校验 apps/web/webapp 下 index.html、bundles 与 config.json。
# 产物：webapp 目录 tar.gz + BUILD_INFO + SHA256SUMS。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='element_web'
REPO_URL='https://github.com/element-hq/element-web.git'
DEFAULT_BRANCH='develop'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$SRC_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
node --version
pnpm --version || true
git --version
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git node pnpm tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done
if ! command -v jq >/dev/null 2>&1; then
    run apt-jq bash -c 'sudo apt-get update -qq && sudo apt-get install -y --no-install-recommends jq'
fi

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git clone --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VER="${REF#v}"
if [ -z "${TAG:-}" ]; then
    VER="$(node -p "require('./apps/web/package.json').version")"
fi
log "version=${VER} commit=${COMMIT}"
export NX_DEFAULT_OUTPUT_STYLE=stream-without-prefixes

echo "==== 2. 安装依赖（layered.sh） ===="
run layered ./scripts/layered.sh
VERSION="$(scripts/get-version-from-git.sh 2>/dev/null || echo "$VER")"
[ -n "${VERSION:-}" ] || VERSION="$VER"
log "VERSION=${VERSION}"

echo "==== 3. 复制默认配置并构建 Web 应用 ===="
cd "$SRC_DIR/apps/web"
run copy-config cp element.io/develop/config.json config.json
run build env CI_PACKAGE=true VERSION="$VERSION" pnpm run build
ls -la "$SRC_DIR/apps/web/webapp" | head -n 30 || true

echo "==== 4. 冒烟校验 ===="
WEBAPP="$SRC_DIR/apps/web/webapp"
[ -f "$WEBAPP/index.html" ] || die "缺少 $WEBAPP/index.html"
[ -f "$WEBAPP/config.json" ] || die "缺少 $WEBAPP/config.json"
[ -d "$WEBAPP/bundles" ] || die "缺少 $WEBAPP/bundles"
grep -qi '<title' "$WEBAPP/index.html" || die "index.html 缺少 title"
BUNDLES_COUNT="$(find "$WEBAPP/bundles" -maxdepth 1 -type f | wc -l)"
[ "$BUNDLES_COUNT" -gt 10 ] || die "bundles 文件数量异常: $BUNDLES_COUNT"
log "PASS: webapp 构建产物完整（bundles=$BUNDLES_COUNT, version=$VERSION）"

echo "==== 5. 打包产物 ===="
tar -C "$SRC_DIR/apps/web" -czf "$ART_DIR/element-web-${VER}-linux-amd64.tar.gz" webapp
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=element-web
version=${VER}
ref=${REF}
commit=${COMMIT}
node_version=$(node --version 2>&1)
pnpm_version=$(pnpm --version 2>&1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
webapp_version=${VERSION}
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: Element Web 构建打包完成（version=${VER} commit=${COMMIT}）"
