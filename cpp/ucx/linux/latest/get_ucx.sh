#!/usr/bin/env bash
# UCX（openucx/ucx）Linux x86_64 源码构建。
# 上游是 Unified Communication X 通信框架，覆盖 InfiniBand/RoCE verbs、rdmacm、
# TCP、共享内存、GPU 等传输层，是 Open MPI / NCCL 等生态的关键底层库。
# 构建：autogen.sh -> contrib/configure-release（Release 优化配置）-> make -> make install；
# 开启 verbs + rdmacm + 多线程 + examples，关闭 Java/Go/CUDA/ROCm/doxygen。
# 冒烟：ucx_info -v 校验版本、ucx_info -d 校验传输层枚举（含 tcp），并编译运行
# 上游 ucp_hello_world 完成本机 UCP 客户端/服务端真实通信。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='ucx'
REPO_URL='https://github.com/openucx/ucx.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ucx"
PREFIX="$WORK_DIR/install"
SMOKE_DIR="$WORK_DIR/smoke"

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
echo "gcc=$(gcc --version 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git autoreconf autoconf automake libtoolize gcc make tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential autoconf automake libtool libtool-bin pkg-config \
    git ca-certificates libibverbs-dev librdmacm-dev libnuma-dev \
    libnl-3-dev libnl-route-3-dev libudev-dev
export PATH="$PATH:/sbin:/usr/sbin"

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 UCX 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. autogen + configure（contrib/configure-release） ===="
run autogen ./autogen.sh
[ -x ./configure ] || die "autogen.sh 后缺少 configure"
run configure ./contrib/configure-release \
    --prefix="$PREFIX" \
    --enable-mt \
    --enable-examples \
    --with-verbs=/usr \
    --with-rdmacm=/usr \
    --without-java \
    --without-go \
    --without-cuda \
    --without-rocm \
    --disable-doxygen-doc
grep -E 'IB verbs|RDMACM|rdmacm|MLX5|CUDA|ROCM|Java|Go |Examples|Thread|multi-thread|VERBS' \
    "$LOG_DIR/configure.log" | sed -n '1,80p' || true

echo "==== 4. 编译与安装 ===="
run build make -j"$(nproc)"
run install make install
[ -x "$PREFIX/bin/ucx_info" ] || die "缺少 ucx_info"
[ -x "$PREFIX/bin/ucx_perftest" ] || die "缺少 ucx_perftest"
[ -f "$PREFIX/include/ucp/api/ucp.h" ] || die "缺少 ucp/api/ucp.h"
LIBDIR="$(dirname "$(find "$PREFIX" -name 'libucp.so' -print -quit)")"
[ -n "$LIBDIR" ] && [ -d "$LIBDIR" ] || die "未找到 libucp.so"
log "PASS: 安装完成 libdir=${LIBDIR}"

echo "==== 5. 冒烟：ucx_info + ucp_hello_world 本机通信 ===="
mkdir -p "$SMOKE_DIR"
export LD_LIBRARY_PATH="$LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
run ucx-info-version "$PREFIX/bin/ucx_info" -v
grep -q "Library version: ${VERSION}" "$LOG_DIR/ucx-info-version.log" \
    || grep -q "API headers version: ${VERSION}" "$LOG_DIR/ucx-info-version.log" \
    || die "ucx_info -v 未输出版本 ${VERSION}"
run ucx-info-devices "$PREFIX/bin/ucx_info" -d
grep -qi 'tcp' "$LOG_DIR/ucx-info-devices.log" || die "ucx_info -d 未列出 tcp 传输层"
grep -Eqi 'verbs|rdmacm' "$LOG_DIR/ucx-info-devices.log" \
    && log "INFO: ucx_info -d 已列出 IB/RDMA 传输能力" \
    || log "WARN: ucx_info -d 未列出 verbs/rdmacm（编译期可能未启用）"

run smoke-link gcc -O2 -Wall -I"$PREFIX/include" \
    "$SRC_DIR/examples/ucp_hello_world.c" \
    -L"$LIBDIR" -Wl,-rpath,"$LIBDIR" \
    -lucp -lucs -lpthread -lrt -lm \
    -o "$SMOKE_DIR/ucp_hello_world"
[ -x "$SMOKE_DIR/ucp_hello_world" ] || die "ucp_hello_world 编译失败"

set +e
timeout 120 "$SMOKE_DIR/ucp_hello_world" >"$LOG_DIR/ucp-server.log" 2>&1 &
srv=$!
client_rc=1
for i in $(seq 1 20); do
    sleep 1
    timeout 45 "$SMOKE_DIR/ucp_hello_world" -n 127.0.0.1 >"$LOG_DIR/ucp-client.log" 2>&1
    client_rc=$?
    if [ "$client_rc" -eq 0 ]; then
        break
    fi
    kill -0 "$srv" 2>/dev/null || break
done
if [ "$client_rc" -ne 0 ]; then
    echo "---- ucp client 失败（exit=${client_rc}） ----" >&2
    cat "$LOG_DIR/ucp-client.log" >&2 || true
    echo "---- ucp server 日志 ----" >&2
    cat "$LOG_DIR/ucp-server.log" >&2 || true
    kill "$srv" 2>/dev/null || true
    wait "$srv" 2>/dev/null || true
    set -e
    die "UCP hello world 客户端/服务端冒烟失败"
fi
wait "$srv"
server_rc=$?
set -e
if [ "$server_rc" -ne 0 ]; then
    cat "$LOG_DIR/ucp-server.log" >&2 || true
    die "UCP hello world 服务端退出码 ${server_rc}"
fi
grep -q 'UCP TEST SUCCESS' "$LOG_DIR/ucp-client.log" || die "UCP 客户端未报告测试成功"
grep -q 'flush_ep completed with status 0' "$LOG_DIR/ucp-server.log" || die "UCP 服务端未正常完成"
log "PASS: UCP hello world 客户端/服务端通信完成"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$PREFIX/." "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== ucx_info -v ===="
    cat "$LOG_DIR/ucx-info-version.log"
    echo
    echo "==== ucx_info -d (head) ===="
    sed -n '1,120p' "$LOG_DIR/ucx-info-devices.log"
    echo
    echo "==== ucp hello server ===="
    cat "$LOG_DIR/ucp-server.log"
    echo
    echo "==== ucp hello client ===="
    cat "$LOG_DIR/ucp-client.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/configure.log" "$ART_DIR/configure.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=openucx/ucx"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "configure=contrib/configure-release --enable-mt --enable-examples --with-verbs=/usr --with-rdmacm=/usr"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=autogen,configure-release,make,make-install,ucx-info-version,ucx-info-devices,ucp-hello-world"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: UCX 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
