#!/usr/bin/env bash
# Mattermost（mattermost/mattermost）Linux x86_64 源码构建。
# Mattermost 是 Go 编写的开源团队协作/即时通讯平台，服务端位于 server（Go 1.27），
# Web 客户端位于 webapp（Node 24 / npm workspaces）。动态解析最新稳定 tag（vX.Y.Z），
# 浅克隆源码；服务端通过上游 Makefile `make build-linux-amd64`（内部先 setup-go-work）
# 编译 mattermost 与 mmctl，Web 端通过 `npm ci --include=dev && npm run build` 产出
# webapp/channels/dist。冒烟：校验 Go 构建信息、运行 mattermost version、检查 Web 产物。
# 产物：包含 bin/mattermost、bin/mmctl、client 静态资源、config/i18n/templates/fonts
# 的 tar.gz + BUILD_INFO + SHA256SUMS。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='mattermost'
REPO_URL='https://github.com/mattermost/mattermost.git'
DEFAULT_BRANCH='master'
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
go version
node --version
npm --version
git --version
make --version | head -n 1 || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git go node npm make tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git clone --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VER="${REF#v}"
log "version=${VER} commit=${COMMIT}"

echo "==== 2. 构建 Mattermost 服务端（Go） ===="
cd "$SRC_DIR/server"
run setup-go-work make setup-go-work
run go-build make build-linux-amd64 GO=go
ls -la "$SRC_DIR/server/bin" || true
BIN_DIR="$SRC_DIR/server/bin"
[ -x "$BIN_DIR/mattermost" ] || die "缺少服务端二进制 $BIN_DIR/mattermost"
[ -x "$BIN_DIR/mmctl" ] || die "缺少 mmctl 二进制 $BIN_DIR/mmctl"

echo "==== 3. 构建 Mattermost Web 客户端（Node/npm） ===="
cd "$SRC_DIR/webapp"
run npm-ci env NODE_OPTIONS=--max-old-space-size=8192 npm ci --include=dev
run webapp-build env NODE_OPTIONS=--max-old-space-size=8192 npm run build
ls -la "$SRC_DIR/webapp/channels/dist" | head -n 30 || true

echo "==== 4. 冒烟校验 ===="
go version -m "$BIN_DIR/mattermost" > "$LOG_DIR/smoke-goversion.log" 2>&1
grep -q 'github.com/mattermost/mattermost/server/v8' "$LOG_DIR/smoke-goversion.log" \
    || { cat "$LOG_DIR/smoke-goversion.log" >&2; die "mattermost 二进制的 Go 模块信息异常"; }
run smoke-version "$BIN_DIR/mattermost" version
grep -q "Version: ${VER}" "$LOG_DIR/smoke-version.log" || { cat "$LOG_DIR/smoke-version.log" >&2; die "mattermost version 输出异常"; }
run smoke-help "$BIN_DIR/mmctl" --help
grep -qi 'usage' "$LOG_DIR/smoke-help.log" || { cat "$LOG_DIR/smoke-help.log" >&2; die "mmctl --help 输出异常"; }
WEB_DIST="$SRC_DIR/webapp/channels/dist"
[ -f "$WEB_DIST/index.html" ] || die "缺少 Web 客户端 index.html"
[ -d "$WEB_DIST/files" ] || die "缺少 Web 客户端 files 目录"
WEB_FILES="$(find "$WEB_DIST" -type f | wc -l)"
[ "$WEB_FILES" -gt 50 ] || die "Web 客户端文件数量异常: $WEB_FILES"
log "PASS: 服务端与 Web 客户端冒烟校验通过（web_files=$WEB_FILES）"

echo "==== 5. 打包产物 ===="
STAGE="$WORK_DIR/stage/mattermost-${VER}"
mkdir -p "$STAGE/bin" "$STAGE/client" "$STAGE/config" "$STAGE/fonts" "$STAGE/templates" "$STAGE/i18n"
cp -a "$BIN_DIR/mattermost" "$BIN_DIR/mmctl" "$STAGE/bin/"
cp -a "$WEB_DIST/." "$STAGE/client/"
cp -a "$SRC_DIR/server/config/README.md" "$STAGE/config/" 2>/dev/null || true
cp -a "$SRC_DIR/server/fonts/." "$STAGE/fonts/" 2>/dev/null || true
cp -a "$SRC_DIR/server/templates/." "$STAGE/templates/" 2>/dev/null || true
cp -a "$SRC_DIR/server/i18n/"*.json "$STAGE/i18n/" 2>/dev/null || true
cp -a "$SRC_DIR/LICENSE.txt" "$STAGE/" 2>/dev/null || true
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/mattermost-${VER}-linux-amd64.tar.gz" "mattermost-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=mattermost
version=${VER}
ref=${REF}
commit=${COMMIT}
go_version=$(go version)
node_version=$(node --version)
npm_version=$(npm --version)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
binaries=mattermost mmctl
web_files=${WEB_FILES}
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: Mattermost 构建打包完成（version=${VER} commit=${COMMIT}）"
