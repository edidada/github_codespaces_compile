#!/usr/bin/env bash
# IMServer Console（juggleim/imserver-console）Linux x86_64 源码构建。
# IMServer Console 是 JuggleIM 的开源管理后台：Vue 3 前端构建产物已提交在
# webconsole/web/dist 并通过 go:embed 内嵌进 Go 服务，同时提供管理 API 与网关。
# 动态解析最新稳定 tag（vX.Y.Z），浅克隆源码，以 CGO_ENABLED=0 编译
# imserver-console 静态二进制，校验内嵌前端标题与 Go 构建信息后打包。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='imserver_console'
REPO_URL='https://github.com/juggleim/imserver-console.git'
DEFAULT_BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
BIN_DIR="$WORK_DIR/bin"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$BIN_DIR"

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
        tail -n 240 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
go version
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git go gcc file tar gzip sha256sum grep; do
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
[ -d "$SRC_DIR/webconsole/web/dist" ] || die "源码缺少内嵌前端 webconsole/web/dist"

echo "==== 2. 编译 imserver-console ===="
run mod-download go mod download
run build env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
    -ldflags "-s -w" -o "$BIN_DIR/imserver-console" main.go
ls -lh "$BIN_DIR/imserver-console"

echo "==== 3. 冒烟校验 ===="
BIN="$BIN_DIR/imserver-console"
[ -x "$BIN" ] || die "缺少产物 $BIN"
run smoke-file file "$BIN"
go version -m "$BIN" > "$LOG_DIR/smoke-goversion.log" 2>&1
grep -q 'github.com/juggleim/imserver-console' "$LOG_DIR/smoke-goversion.log" \
    || { cat "$LOG_DIR/smoke-goversion.log" >&2; die "二进制的 Go 构建信息缺少 imserver-console 模块"; }
if grep -aq 'IM 管理后台' "$BIN"; then
    log "PASS: 二进制包含内嵌管理后台前端 (IM 管理后台)"
else
    die "二进制中未找到内嵌前端标题，go:embed 可能未生效"
fi
set +e
SMOKE_OUT="$(cd "$WORK_DIR" && timeout 8 "$BIN" 2>&1)"
SMOKE_RC=$?
set -e
printf '%s\n' "$SMOKE_OUT" > "$LOG_DIR/smoke-run.log"
log "imserver-console 启动冒烟 exit=${SMOKE_RC}（超时/缺配置退出属预期）"
if printf '%s\n' "$SMOKE_OUT" | grep -q 'panic:'; then
    tail -n 80 "$LOG_DIR/smoke-run.log" >&2 || true
    die "imserver-console 启动时发生 panic"
fi
log "PASS: imserver-console 可执行且无 panic"

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/imserver-console-${VER}"
mkdir -p "$STAGE/conf"
cp -a "$BIN" "$STAGE/"
chmod +x "$STAGE/imserver-console"
cp -a "$SRC_DIR/conf/config.yml" "$STAGE/conf/"
cp -a "$SRC_DIR/README.md" "$SRC_DIR/LICENSE" "$STAGE/"
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/imserver-console-${VER}-linux-amd64.tar.gz" "imserver-console-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=imserver-console
version=${VER}
ref=${REF}
commit=${COMMIT}
go_version=$(go version)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
binaries=imserver-console
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: IMServer Console 构建打包完成（version=${VER} commit=${COMMIT}）"
