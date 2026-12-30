#!/usr/bin/env bash
# Open MPI（open-mpi/ompi）Linux x86_64 源码构建。
# 上游是高性能 MPI 通信库，v5 通过 PML UCX 使用 UCX 的 InfiniBand/RoCE/TCP/共享内存传输。
# 构建：下载官方 release 源码包（自带 configure 与 3rd-party 子项目）-> configure
# （启用系统 UCX，关闭 OpenSHMEM/Fortran/man）-> make -> make install；
# 冒烟：mpirun/ompi_info 版本检查、确认 mca_pml_ucx.so 已安装，
# 用 mpicc 编译 MPI Hello + Allreduce 并用 mpirun --mca pml ucx -np 2 真实运行。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='openmpi'
REPO_URL='https://github.com/open-mpi/ompi.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR=""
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
        tail -n 260 "$logf" >&2 || true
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
for p in git curl tar bzip2 gcc make perl python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖（含 apt 提供 UCX/verbs/rdmacm 开发包） ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential autoconf automake libtool libtool-bin pkg-config \
    git curl ca-certificates bzip2 perl python3 flex bison gawk \
    libnuma-dev libucx-dev libibverbs-dev librdmacm-dev \
    libnl-3-dev libnl-route-3-dev libudev-dev zlib1g-dev
export PATH="$PATH:/sbin:/usr/sbin"
if [ -f /usr/include/ucp/api/ucp.h ]; then
    log "UCX headers: /usr/include/ucp/api/ucp.h"
else
    die "apt 未安装 libucx-dev（缺少 /usr/include/ucp/api/ucp.h）"
fi

echo "==== 2. 解析最新稳定版本并下载官方 release 源码包 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 Open MPI 稳定版本"
VERSION="${TAG#v}"
SERIES="$(printf '%s' "$VERSION" | cut -d. -f1-2)"
COMMIT="$(git ls-remote "$REPO_URL" "refs/tags/${TAG}^{}" | awk '{print $1}' | head -n 1 || true)"
if [ -z "$COMMIT" ]; then
    COMMIT="$(git ls-remote "$REPO_URL" "refs/tags/${TAG}" | awk '{print $1}' | head -n 1 || true)"
fi
SHORT_COMMIT="${COMMIT:0:7}"
TARBALL="$WORK_DIR/openmpi-${VERSION}.tar.bz2"
URL="https://download.open-mpi.org/release/open-mpi/v${SERIES}/openmpi-${VERSION}.tar.bz2"
log "稳定 tag=${TAG} version=${VERSION} commit=${SHORT_COMMIT}"
log "下载官方源码包: ${URL}"
run download curl -fL --retry 4 --retry-delay 5 --connect-timeout 30 \
    --max-time 900 -o "$TARBALL" "$URL"
[ -s "$TARBALL" ] || die "Open MPI 源码包下载为空"
run extract tar -xjf "$TARBALL" -C "$WORK_DIR"
SRC_DIR="$WORK_DIR/openmpi-${VERSION}"
[ -x "$SRC_DIR/configure" ] || die "源码包内缺少 configure"
[ -d "$SRC_DIR/3rd-party" ] || die "源码包内缺少 3rd-party"
cd "$SRC_DIR"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. configure（UCX PML + 精简不需要的绑定/文档） ===="
run configure ./configure \
    --prefix="$PREFIX" \
    --disable-oshmem \
    --disable-mpi-fortran \
    --disable-man-pages \
    --with-ucx=/usr \
    --with-ucx-libdir=/usr/lib/x86_64-linux-gnu
grep -Ei 'UCX|Open MPI configuration|Networking support|PML|Fortran|OpenSHMEM|man pages' \
    "$LOG_DIR/configure.log" | sed -n '1,100p' || true

echo "==== 4. 编译与安装 ===="
run build make -j"$(nproc)"
run install make install
[ -x "$PREFIX/bin/mpirun" ] || die "安装后缺少 mpirun"
[ -x "$PREFIX/bin/mpicc" ] || die "安装后缺少 mpicc"
[ -x "$PREFIX/bin/ompi_info" ] || die "安装后缺少 ompi_info"
LIBDIR="$(dirname "$(find "$PREFIX" -name 'libmpi.so' -print -quit || true)")"
[ -d "$LIBDIR" ] || die "未找到 libmpi.so"
log "PASS: 安装完成 libdir=${LIBDIR}（UCX PML 以静态 MCA 组件编入）"

echo "==== 5. 冒烟：版本 + mpicc 编译 + mpirun (PML UCX) 2 ranks ===="
mkdir -p "$SMOKE_DIR"
export PATH="$PREFIX/bin:$PATH"
export LD_LIBRARY_PATH="$LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export OMPI_ALLOW_RUN_AS_ROOT=1
export OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1

run mpirun-version "$PREFIX/bin/mpirun" --version
run ompi-info-version "$PREFIX/bin/ompi_info" --version
run ompi-info-pml-ucx "$PREFIX/bin/ompi_info" --param pml ucx --level 9
grep -qi 'ucx' "$LOG_DIR/ompi-info-pml-ucx.log" || die "ompi_info 未列出 PML UCX 组件"
log "PASS: PML UCX 组件可用（$(grep -m1 -i 'pml: ucx\\|component.*ucx' "$LOG_DIR/ompi-info-pml-ucx.log" || echo 'see log')）"

cat >"$SMOKE_DIR/mpi_hello.c" <<'EOF'
#include <mpi.h>
#include <stdio.h>

int main(int argc, char **argv) {
    int rank = -1, size = -1, sum = -1;
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    MPI_Barrier(MPI_COMM_WORLD);
    printf("MPI hello from rank %d of %d\n", rank, size);
    MPI_Allreduce(&rank, &sum, 1, MPI_INT, MPI_SUM, MPI_COMM_WORLD);
    if (rank == 0) {
        printf("MPI_Allreduce rank sum = %d\n", sum);
    }
    MPI_Finalize();
    return 0;
}
EOF
run mpicc-build "$PREFIX/bin/mpicc" -O2 "$SMOKE_DIR/mpi_hello.c" -o "$SMOKE_DIR/mpi_hello"
# 托管 runner 无可用 InfiniBand/RoCE 设备：UCX 强制走 TCP/self/shared-memory，避免探测 verbs 失败。
# Open MPI 5 默认 opal_common_ucx_tls 仅接受 IB 传输且 devices 默认 mlx*，
# 因此还需放开 opal_common_ucx_tls/opal_common_ucx_devices 为 any，否则 PML UCX 初始化返回失败。
run mpirun-ucx env UCX_TLS=tcp,self,sm UCX_NET_DEVICES=lo UCX_LOG_LEVEL=warn \
    timeout 240 "$PREFIX/bin/mpirun" \
    --oversubscribe --bind-to none --mca pml ucx \
    --mca opal_common_ucx_tls any --mca opal_common_ucx_devices any \
    -np 2 "$SMOKE_DIR/mpi_hello"
grep -q 'MPI hello from rank 0 of 2' "$LOG_DIR/mpirun-ucx.log" || die "mpirun 未看到 rank 0 输出"
grep -q 'MPI hello from rank 1 of 2' "$LOG_DIR/mpirun-ucx.log" || die "mpirun 未看到 rank 1 输出"
grep -q 'MPI_Allreduce rank sum = 1' "$LOG_DIR/mpirun-ucx.log" || die "MPI_Allreduce 结果不正确"
log "PASS: mpirun PML UCX 双进程通信/归约冒烟通过"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$PREFIX/." "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md" 2>/dev/null || true
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

cp "$TARBALL" "$ART_DIR/${NAME}-${VERSION}-source.tar.bz2"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== mpirun --version ===="
    cat "$LOG_DIR/mpirun-version.log"
    echo
    echo "==== ompi_info --version ===="
    cat "$LOG_DIR/ompi-info-version.log"
    echo
    echo "==== ompi_info --param pml ucx --level 9 ===="
    cat "$LOG_DIR/ompi-info-pml-ucx.log"
    echo
    echo "==== mpirun PML UCX 2 ranks ===="
    cat "$LOG_DIR/mpirun-ucx.log"
    echo
    echo "==== configure summary (grep) ===="
    grep -Ei 'UCX|Open MPI configuration|Networking support|PML|Fortran|OpenSHMEM|man pages' \
        "$LOG_DIR/configure.log" | sed -n '1,120p' || true
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/configure.log" "$ART_DIR/configure.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=open-mpi/ompi"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "ucx_package=$(dpkg-query -W -f='${Package}=${Version}' libucx-dev 2>/dev/null || true)"
    echo "configure=--disable-oshmem --disable-mpi-fortran --disable-man-pages --with-ucx=/usr"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=official-tarball,configure,make,make-install,mpirun-version,ompi-info,mca-pml-ucx,mpicc-build,mpirun-ucx-2ranks-allreduce"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.bz2" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Open MPI 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
