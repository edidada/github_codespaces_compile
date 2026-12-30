#!/usr/bin/env bash
# perftest（linux-rdma/perftest）Linux x86_64 源码构建。
# 上游是 InfiniBand / RoCE 的官方性能测试工具集：ib_send_bw/lat、ib_write_bw/lat、
# ib_read_bw/lat、ib_atomic_bw/lat、raw_ethernet_* 等，依赖 libibverbs + librdmacm。
# 构建：autogen.sh -> configure -> make -> make install（DESTDIR 暂存），
# 冒烟：运行业已安装的 ib_send_bw / ib_write_bw / ib_read_bw / ib_send_lat -V，
# 校验版本输出与上游定义的 VERSION_EXIT=10 退出码。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='perftest'
REPO_URL='https://github.com/linux-rdma/perftest.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/perftest"
STAGE_ROOT="$WORK_DIR/stage"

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
        tail -n 220 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

smoke_version() {
    local bin="$1"
    local name="$2"
    local out rc
    log "开始 ${name}: ${bin} -V"
    set +e
    out="$("$bin" -V 2>&1)"
    rc=$?
    set -e
    printf '%s\n' "$out" >"$LOG_DIR/${name}.log"
    # upstream VERSION_EXIT 旧版本为 10，新版本为 1；只要不是启动崩溃且输出版本即可。
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ] && [ "$rc" -ne 10 ]; then
        cat "$LOG_DIR/${name}.log" >&2 || true
        die "${name} 版本自检异常退出 rc=${rc}"
    fi
    printf '%s\n' "$out" | grep -q 'Version:' || die "${name} 未输出版本信息"
    log "PASS: ${name} -> $(printf '%s\n' "$out" | grep 'Version:' | head -n 1)"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "gcc=$(gcc --version 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git autoconf automake libtoolize gcc make tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential autoconf automake libtool libtool-bin pkg-config \
    git ca-certificates libibverbs-dev librdmacm-dev libibumad-dev \
    libnl-3-dev libnl-route-3-dev libudev-dev libpci-dev
export PATH="$PATH:/sbin:/usr/sbin"

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^[0-9]{2}\.[0-9]+\.[0-9]+$' \
    | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 perftest 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#perftest-}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. autogen + configure ===="
run autogen ./autogen.sh
[ -x ./configure ] || die "autogen.sh 后缺少 configure"
run configure ./configure --prefix=/usr
grep -E 'checking for (infiniband/verbs|rdmacm|libibverbs|librdmacm)|HAVE_REG_DMABUF_MR|HAVE_IB_DM_DMABUF' \
    "$LOG_DIR/configure.log" | sed -n '1,30p' || true

echo "==== 4. 编译与安装到 DESTDIR ===="
run build make -j"$(nproc)"
run install make install DESTDIR="$STAGE_ROOT"
BINDIR="$STAGE_ROOT/usr/bin"
[ -d "$BINDIR" ] || die "安装后缺少 $BINDIR"
for b in ib_send_bw ib_send_lat ib_write_bw ib_write_lat ib_read_bw ib_read_lat ib_atomic_bw; do
    [ -x "$BINDIR/$b" ] || die "缺少已安装二进制 $b"
done
log "PASS: 安装完成，二进制数量 $(find "$BINDIR" -maxdepth 1 -type f -executable | wc -l | tr -d ' ')"

echo "==== 5. 冒烟：版本自检（perftest VERSION_EXIT=10） ===="
smoke_version "$BINDIR/ib_send_bw"  smoke-ib-send-bw
smoke_version "$BINDIR/ib_write_bw" smoke-ib-write-bw
smoke_version "$BINDIR/ib_read_bw"  smoke-ib-read-bw
smoke_version "$BINDIR/ib_send_lat" smoke-ib-send-lat
{
    for f in smoke-ib-send-bw smoke-ib-write-bw smoke-ib-read-bw smoke-ib-send-lat; do
        echo "==== ${f} ===="
        cat "$LOG_DIR/${f}.log"
        echo
    done
} >"$ART_DIR/BUILD_SMOKE.log"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_ROOT/." "$PKG_ROOT/"
cp "$SRC_DIR/README" "$PKG_ROOT/README"
cp "$SRC_DIR/COPYING" "$PKG_ROOT/COPYING" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"
cp "$LOG_DIR/configure.log" "$ART_DIR/configure.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=linux-rdma/perftest"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=autotools-configure,make,make-install,ib-send-bw-version,ib-write-bw-version,ib-read-bw-version,ib-send-lat-version"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: perftest 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
