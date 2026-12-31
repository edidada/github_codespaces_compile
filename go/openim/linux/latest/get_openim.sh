#!/usr/bin/env bash
# OpenIM Server（OpenIMSDK/Open-IM-Server）Linux x86_64 源码构建。
# OpenIM 是 Go 编写的开源即时通讯服务端，包含 API、消息网关、推送、消息传输与
# 多个 RPC 微服务。动态解析最新稳定 tag（vX.Y.Z），浅克隆源码；安装 mage 后执行
# `mage build` 编译 _output/bin/platforms/linux/amd64 下全部服务二进制。
# 冒烟：校验二进制 ELF 与 Go 构建信息，并运行 openim-api --help 检查命令行可用。
# 产物：携带 config/start-config.yml 的 tar.gz 与 BUILD_INFO/SHA256SUMS。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='openim'
REPO_URL='https://github.com/OpenIMSDK/Open-IM-Server.git'
DEFAULT_BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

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
git --version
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

echo "==== 2. 安装 mage 并编译全部服务 ===="
export PATH="$(go env GOPATH)/bin:$PATH"
run mage-install go install github.com/magefile/mage@latest
run mod-download go mod download
run build mage build
ls -la "$SRC_DIR/_output/bin/platforms/linux/amd64" || true

BIN_DIR="$SRC_DIR/_output/bin/platforms/linux/amd64"
EXPECTED=(openim-api openim-crontask openim-msggateway openim-msgtransfer openim-push \
    openim-rpc-auth openim-rpc-conversation openim-rpc-friend openim-rpc-group \
    openim-rpc-msg openim-rpc-third openim-rpc-user)
for b in "${EXPECTED[@]}"; do
    [ -x "$BIN_DIR/$b" ] || die "缺少产物二进制: $BIN_DIR/$b"
done
log "PASS: 已生成 ${#EXPECTED[@]} 个服务二进制"

echo "==== 3. 冒烟校验 ===="
run smoke-file file "${EXPECTED[@]/#/$BIN_DIR/}"
for b in "${EXPECTED[@]}"; do
    go version -m "$BIN_DIR/$b" > "$LOG_DIR/smoke-goversion-${b}.log" 2>&1
    grep -q 'github.com/openimsdk/open-im-server/v3' "$LOG_DIR/smoke-goversion-${b}.log" \
        || die "二进制 $b 的 Go 构建信息缺少 open-im-server 模块"
done
log "PASS: 全部二进制均为 Go ELF 且模块信息正确"

set +e
HELP_OUT="$(timeout 20 "$BIN_DIR/openim-api" --help 2>&1)"
HELP_RC=$?
set -e
printf '%s\n' "$HELP_OUT" > "$LOG_DIR/smoke-help.log"
log "openim-api --help exit=${HELP_RC}"
if ! printf '%s\n' "$HELP_OUT" | grep -qi 'usage'; then
    tail -n 60 "$LOG_DIR/smoke-help.log" >&2 || true
    die "openim-api --help 未输出 Usage"
fi
log "PASS: openim-api --help 输出 Usage"

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/openim-server-${VER}"
mkdir -p "$STAGE/bin" "$STAGE/config"
cp -a "$BIN_DIR/." "$STAGE/bin/"
cp -a "$SRC_DIR/config/." "$STAGE/config/"
cp -a "$SRC_DIR/start-config.yml" "$SRC_DIR/README.md" "$SRC_DIR/LICENSE" "$STAGE/"
chmod +x "$STAGE/bin/"*
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/openim-server-${VER}-linux-amd64.tar.gz" "openim-server-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=openim-server
version=${VER}
ref=${REF}
commit=${COMMIT}
go_version=$(go version)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
binaries=${EXPECTED[*]}
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: OpenIM Server 构建打包完成（version=${VER} commit=${COMMIT}）"
