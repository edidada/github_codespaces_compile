#!/usr/bin/env bash
# WuKongIM（WuKongIM/WuKongIM）Linux x86_64 源码构建。
# WuKongIM 是 Go 编写的分布式即时通讯服务端，提供单二进制 wukongim 与命令行工具 wkcli。
# 动态解析最新稳定 tag（vX.Y.Z），浅克隆源码，以 CGO_ENABLED=0 编译 cmd/wukongim
# 和 cmd/wkcli（注入版本/提交信息）。冒烟：运行 `wukongim version` 与 `wkcli version`
# 校验版本号，检查 Go 构建信息；打包二进制 + 示例配置 + 许可证为 tar.gz。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='wukongim'
REPO_URL='https://github.com/WuKongIM/WuKongIM.git'
DEFAULT_BRANCH='main'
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

echo "==== 2. 编译 wukongim 与 wkcli ===="
run mod-download go mod download
run build-wukongim env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
    -ldflags "-s -w -buildid= -X main.buildVersion=${VER} -X main.buildCommit=${COMMIT} -X main.buildSource=source" \
    -o "$BIN_DIR/wukongim" ./cmd/wukongim
run build-wkcli env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
    -ldflags "-s -w -buildid= -X main.buildVersion=${VER} -X main.buildCommit=${COMMIT} -X main.buildSource=source" \
    -o "$BIN_DIR/wkcli" ./cmd/wkcli
ls -lh "$BIN_DIR"

echo "==== 3. 冒烟校验 ===="
for b in wukongim wkcli; do
    [ -x "$BIN_DIR/$b" ] || die "缺少产物 $BIN_DIR/$b"
    go version -m "$BIN_DIR/$b" > "$LOG_DIR/smoke-goversion-${b}.log" 2>&1
    grep -q 'github.com/WuKongIM/WuKongIM' "$LOG_DIR/smoke-goversion-${b}.log" \
        || die "二进制 $b 的 Go 构建信息缺少 WuKongIM 模块"
    "$BIN_DIR/$b" version > "$LOG_DIR/smoke-version-${b}.log" 2>&1 || die "$b version 运行失败"
    grep -q "version=${VER}" "$LOG_DIR/smoke-version-${b}.log" \
        || { cat "$LOG_DIR/smoke-version-${b}.log" >&2; die "$b version 输出缺少期望版本 ${VER}"; }
    log "PASS: $b version -> $(cat "$LOG_DIR/smoke-version-${b}.log")"
done
run smoke-file file "$BIN_DIR/wukongim" "$BIN_DIR/wkcli"

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/wukongim-${VER}"
mkdir -p "$STAGE"
cp -a "$BIN_DIR/wukongim" "$BIN_DIR/wkcli" "$STAGE/"
cp -a "$SRC_DIR/wukongim.toml.example" "$SRC_DIR/README.md" "$SRC_DIR/LICENSE" "$STAGE/"
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/wukongim-${VER}-linux-amd64.tar.gz" "wukongim-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=wukongim
version=${VER}
ref=${REF}
commit=${COMMIT}
go_version=$(go version)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
binaries=wukongim wkcli
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: WuKongIM 构建打包完成（version=${VER} commit=${COMMIT}）"
