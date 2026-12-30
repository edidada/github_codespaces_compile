#!/usr/bin/env bash
# rdma-core（linux-rdma/rdma-core）Linux x86_64 源码构建。
# 上游是 Linux 内核 RDMA/InfiniBand 子系统的用户态库与守护进程：
# libibverbs、librdmacm、libibumad、libibmad、libibnetdisc、各硬件 provider
# （mlx5/mlx4/rxe/siw/irdma/efa/bnxt_re/hns/...）、infiniband-diags 与示例。
# 构建：CMake + Ninja，Release；开启静态库，关闭 pyverbs/man/valgrind 以适配
# 无 GPU/IB 硬件的托管 runner；安装到 DESTDIR=/usr 布局，冒烟用真实链接测试
# 调用 libibverbs + librdmacm 枚举设备与创建事件通道。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='rdma_core'
REPO_URL='https://github.com/linux-rdma/rdma-core.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/rdma-core"
STAGE_ROOT="$WORK_DIR/stage"
BUILD_DIR="$SRC_DIR/build"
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
        tail -n 220 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "gcc=$(gcc --version 2>&1 | head -n 1 || true)"
echo "cmake=$(cmake --version 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git cmake ninja gcc awk sed tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build pkg-config git ca-certificates \
    libnl-3-dev libnl-route-3-dev libudev-dev libsystemd-dev \
    python3 python3-dev
export PATH="$PATH:/sbin:/usr/sbin"
command -v ldconfig >/dev/null 2>&1 || die "ldconfig 不在 PATH"

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+(\.[0-9]+)+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 rdma-core 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. CMake 配置（Release + 静态库，关闭 pyverbs/man/valgrind） ===="
run configure cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=lib/x86_64-linux-gnu \
    -DENABLE_STATIC=1 \
    -DENABLE_VALGRIND=0 \
    -DNO_PYVERBS=1 \
    -DNO_MAN_PAGES=1
grep -E 'NL_|UDev|Systemd|CMAKE_BUILD_TYPE|CMAKE_INSTALL_PREFIX|ENABLE_STATIC' \
    "$LOG_DIR/configure.log" | sed -n '1,40p' || true

echo "==== 4. 编译与安装到 DESTDIR ===="
run build cmake --build "$BUILD_DIR" --parallel "$(nproc)"
run install env DESTDIR="$STAGE_ROOT" cmake --install "$BUILD_DIR"
PREFIX="$STAGE_ROOT/usr"
[ -f "$PREFIX/include/infiniband/verbs.h" ] || die "缺少 infiniband/verbs.h"
[ -f "$PREFIX/include/rdma/rdma_cma.h" ] || die "缺少 rdma/rdma_cma.h"
IBV_LIB="$(find "$PREFIX/lib" -type f -name 'libibverbs.so.1*' -print -quit || true)"
RDMACM_LIB="$(find "$PREFIX/lib" -type f -name 'librdmacm.so.1*' -print -quit || true)"
[ -n "$IBV_LIB" ] || die "未找到 libibverbs.so.1"
[ -n "$RDMACM_LIB" ] || die "未找到 librdmacm.so.1"
LIBDIR="$(dirname "$IBV_LIB")"
log "PASS: 安装完成 libdir=${LIBDIR}"
find "$PREFIX" -maxdepth 4 \( -name 'libibverbs.so*' -o -name 'librdmacm.so*' \
    -o -name 'libibumad.so*' -o -name 'ibv_devinfo' -o -name 'rping' \) \
    | sort | sed -n '1,60p' || true
find "$PREFIX" -path '*libibverbs/*' -name '*.so*' | wc -l | awk '{print "provider modules: "$1}'

echo "==== 5. 冒烟：编译并运行 libibverbs + librdmacm 链接程序 ===="
mkdir -p "$SMOKE_DIR"
cat >"$SMOKE_DIR/rdma_smoke.c" <<'EOF'
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <infiniband/verbs.h>
#include <rdma/rdma_cma.h>

int main(void) {
    int n = -1;
    struct ibv_device **list = ibv_get_device_list(&n);
    if (!list) {
        fprintf(stderr, "ibv_get_device_list failed: %s\n", strerror(errno));
        return 1;
    }
    printf("ibv_get_device_list: %d device(s)\n", n);
    ibv_free_device_list(list);

    struct rdma_event_channel *ch = rdma_create_event_channel();
    if (!ch) {
        if (errno == ENODEV || errno == ENOENT) {
            printf("rdma_create_event_channel: no RDMA device (%s), expected on runner\n",
                   strerror(errno));
            return 0;
        }
        fprintf(stderr, "rdma_create_event_channel failed: %s\n", strerror(errno));
        return 2;
    }
    printf("rdma_create_event_channel: ok\n");
    rdma_destroy_event_channel(ch);
    return 0;
}
EOF
run smoke-compile gcc -O2 -Wall -Wextra \
    -I"$PREFIX/include" "$SMOKE_DIR/rdma_smoke.c" \
    -L"$LIBDIR" -Wl,-rpath,"$LIBDIR" -libverbs -lrdmacm \
    -o "$SMOKE_DIR/rdma_smoke"
export LD_LIBRARY_PATH="$LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
if [ -d "$LIBDIR/libibverbs" ]; then
    export LD_LIBRARY_PATH="$LIBDIR/libibverbs:$LD_LIBRARY_PATH"
fi
run smoke-run "$SMOKE_DIR/rdma_smoke"
grep -Eq 'rdma_create_event_channel: (ok|no RDMA device)' "$LOG_DIR/smoke-run.log" \
    || die "rdma 冒烟输出不符合预期"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_ROOT/." "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR"/COPYING* "$PKG_ROOT/" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
cp "$SMOKE_DIR/rdma_smoke.c" "$PKG_ROOT/rdma_smoke.c"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== rdma_smoke.c ===="
    cat "$SMOKE_DIR/rdma_smoke.c"
    echo
    echo "==== smoke-run ===="
    cat "$LOG_DIR/smoke-run.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/configure.log" "$ART_DIR/configure.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=linux-rdma/rdma-core"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "cmake=$(cmake --version | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=cmake-release-build,install-layout,compile-link-libibverbs-librdmacm,smoke-run"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: rdma-core 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
