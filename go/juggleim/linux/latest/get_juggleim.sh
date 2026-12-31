#!/usr/bin/env bash
# JuggleIM im-server（juggleim/im-server）Linux x86_64 源码构建。
# JuggleIM 是 Go 编写的多租户即时通讯引擎，由 launcher 入口聚合消息、身份、
# 会话、推送、文件、机器人等模块。动态解析最新稳定 tag（vX.Y.Z），浅克隆源码，
# 按上游 Dockerfile 在 launcher 目录构建静态二进制 imserver，并附带 run.sh、
# config_template.yaml、SQL 迁移脚本与 README 打包为 tar.gz。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='juggleim'
REPO_URL='https://github.com/juggleim/im-server.git'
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
for p in git go gcc file tar gzip sha256sum; do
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

echo "==== 2. 编译 imserver ===="
run mod-download go mod download
(
    cd "$SRC_DIR/launcher"
    run build env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
        -ldflags "-s -w" -o "$BIN_DIR/imserver" main.go
)
ls -lh "$BIN_DIR/imserver"

echo "==== 3. 冒烟校验 ===="
[ -x "$BIN_DIR/imserver" ] || die "缺少产物 $BIN_DIR/imserver"
run smoke-file file "$BIN_DIR/imserver"
go version -m "$BIN_DIR/imserver" > "$LOG_DIR/smoke-goversion.log" 2>&1
grep -q 'im-server' "$LOG_DIR/smoke-goversion.log" \
    || { cat "$LOG_DIR/smoke-goversion.log" >&2; die "imserver 的 Go 构建信息缺少 im-server 模块"; }
set +e
SMOKE_OUT="$(cd "$WORK_DIR" && timeout 8 "$BIN_DIR/imserver" 2>&1)"
SMOKE_RC=$?
set -e
printf '%s\n' "$SMOKE_OUT" > "$LOG_DIR/smoke-run.log"
log "imserver 启动冒烟 exit=${SMOKE_RC}（超时/缺配置退出属预期）"
if printf '%s\n' "$SMOKE_OUT" | grep -q 'panic:'; then
    tail -n 80 "$LOG_DIR/smoke-run.log" >&2 || true
    die "imserver 启动时发生 panic"
fi
log "PASS: imserver 可执行且无 panic"

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/imserver-${VER}"
mkdir -p "$STAGE"
cp -a "$BIN_DIR/imserver" "$STAGE/"
cp -a "$SRC_DIR/launcher/scripts/run.sh" "$SRC_DIR/launcher/scripts/config_template.yaml" "$STAGE/"
chmod +x "$STAGE/imserver" "$STAGE/run.sh"
cp -a "$SRC_DIR/README.md" "$SRC_DIR/LICENSE" "$STAGE/"
[ -d "$SRC_DIR/sql" ] && cp -a "$SRC_DIR/sql" "$STAGE/"
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/imserver-${VER}-linux-amd64.tar.gz" "imserver-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=juggleim-imserver
version=${VER}
ref=${REF}
commit=${COMMIT}
go_version=$(go version)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
binaries=imserver
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: JuggleIM im-server 构建打包完成（version=${VER} commit=${COMMIT}）"
