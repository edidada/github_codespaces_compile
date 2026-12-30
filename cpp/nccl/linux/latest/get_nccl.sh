#!/usr/bin/env bash
# NCCL（NVIDIA/nccl）Linux x86_64 源码构建。
# 上游是面向 NVIDIA GPU 的集合通信库（all-reduce/all-gather/broadcast/reduce-scatter 等），
# 支持 PCIe/NVLink/NVSwitch 以及 InfiniBand Verbs / RoCE 网络。构建机无 GPU，
# 从 NVIDIA ubuntu2404 仓库安装 CUDA 12.8 toolkit 后仅做源码编译：
# make src.build -> make install，目标架构固定为 A100(sm_80) + H100(sm_90) 以控制体积与耗时。
# 冒烟：编译并运行链接 libnccl 的 C 程序，调用 ncclGetVersion / ncclGetUniqueId。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='nccl'
REPO_URL='https://github.com/NVIDIA/nccl.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/nccl"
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
for p in git curl dpkg gcc make tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装基础依赖与 CUDA 12.8 toolkit ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl wget gnupg2 git file make
KEYRING_DEB="$WORK_DIR/cuda-keyring_1.1-1_all.deb"
run cuda-keyring curl -fsSL --retry 4 --retry-delay 5 \
    -o "$KEYRING_DEB" \
    "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb"
run cuda-keyring-install sudo dpkg -i "$KEYRING_DEB"
run apt-update-cuda sudo apt-get update -qq
run apt-cuda sudo apt-get install -y --no-install-recommends cuda-toolkit-12-8
sudo apt-get clean

if [ -x /usr/local/cuda-12.8/bin/nvcc ]; then
    export CUDA_HOME=/usr/local/cuda-12.8
elif [ -x /usr/local/cuda/bin/nvcc ]; then
    export CUDA_HOME=/usr/local/cuda
else
    ls -la /usr/local || true
    die "未找到 nvcc（CUDA 12.8 toolkit 安装异常）"
fi
export PATH="$CUDA_HOME/bin:$PATH"
export LD_LIBRARY_PATH="$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
run nvcc-version nvcc --version
grep -q 'release 12\.8' "$LOG_DIR/nvcc-version.log" || die "nvcc 版本不是 12.8"
log "CUDA_HOME=${CUDA_HOME}"

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 NCCL 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 编译 NCCL（CUDA 12.8, sm_80 + sm_90） ===="
NVCC_GENCODE='-gencode=arch=compute_80,code=sm_80 -gencode=arch=compute_90,code=sm_90'
run build make -j"$(nproc)" src.build \
    CUDA_HOME="$CUDA_HOME" \
    NVCC_GENCODE="$NVCC_GENCODE" \
    NCCL_GIT_BRANCH="$TAG" \
    NCCL_GIT_COMMIT_HASH="$COMMIT"
[ -f "$SRC_DIR/build/lib/libnccl.so.2" ] || die "缺少 build/lib/libnccl.so.2"
[ -f "$SRC_DIR/build/lib/libnccl_static.a" ] || die "缺少 build/lib/libnccl_static.a"
[ -f "$SRC_DIR/build/include/nccl.h" ] || die "缺少 build/include/nccl.h"
log "PASS: 编译完成 $(ls -lh "$SRC_DIR/build/lib/libnccl.so.2" | awk '{print $5}')"

echo "==== 4. 安装到暂存前缀 ===="
run install make install PREFIX="$PREFIX"
LIBDIR="$PREFIX/lib"
[ -e "$LIBDIR/libnccl.so.2" ] || die "安装后缺少 libnccl.so.2"
[ -f "$PREFIX/include/nccl.h" ] || die "安装后缺少 nccl.h"
LIBFLAG='-lnccl'
if [ ! -e "$LIBDIR/libnccl.so" ]; then
    LIBFLAG='-l:libnccl.so.2'
fi
log "PASS: 安装完成 prefix=${PREFIX}"

echo "==== 5. 冒烟：链接 libnccl 并调用 ncclGetVersion / ncclGetUniqueId ===="
mkdir -p "$SMOKE_DIR"
cat >"$SMOKE_DIR/nccl_smoke.c" <<'EOF'
#include <nccl.h>
#include <stdio.h>

int main(void) {
    int version = 0;
    ncclResult_t rc = ncclGetVersion(&version);
    if (rc != ncclSuccess) {
        fprintf(stderr, "ncclGetVersion failed: %d\n", (int)rc);
        return 1;
    }
    printf("NCCL_VERSION_CODE=%d\n", version);

    ncclUniqueId id;
    rc = ncclGetUniqueId(&id);
    if (rc != ncclSuccess) {
        fprintf(stderr, "ncclGetUniqueId failed: %d\n", (int)rc);
        return 2;
    }
    printf("ncclGetUniqueId: ok (uniqueId size=%zu bytes)\n", sizeof(id));
    return 0;
}
EOF
export LD_LIBRARY_PATH="$LIBDIR:$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
run smoke-compile gcc -O2 -Wall -Wextra \
    -I"$PREFIX/include" -I"$CUDA_HOME/include" "$SMOKE_DIR/nccl_smoke.c" \
    -L"$LIBDIR" -Wl,-rpath,"$LIBDIR" "$LIBFLAG" \
    -L"$CUDA_HOME/lib64" -Wl,-rpath,"$CUDA_HOME/lib64" \
    -o "$SMOKE_DIR/nccl_smoke"
run smoke-run "$SMOKE_DIR/nccl_smoke"
grep -Eq 'NCCL_VERSION_CODE=[0-9]+' "$LOG_DIR/smoke-run.log" || die "ncclGetVersion 输出异常"
grep -q 'ncclGetUniqueId: ok' "$LOG_DIR/smoke-run.log" || die "ncclGetUniqueId 冒烟失败"
log "PASS: $(cat "$LOG_DIR/smoke-run.log" | tr '\n' ' ')"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$PREFIX/." "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR/LICENSE.txt" "$PKG_ROOT/LICENSE.txt"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
cp "$SMOKE_DIR/nccl_smoke.c" "$PKG_ROOT/nccl_smoke.c"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== nvcc --version ===="
    cat "$LOG_DIR/nvcc-version.log"
    echo
    echo "==== nccl_smoke.c ===="
    cat "$SMOKE_DIR/nccl_smoke.c"
    echo
    echo "==== smoke-run ===="
    cat "$LOG_DIR/smoke-run.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=NVIDIA/nccl"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "cuda=$(nvcc --version | grep -o 'release [0-9.]*' | head -n 1)"
    echo "nvcc_gencode=${NVCC_GENCODE}"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=src-build,make-install,nccl-get-version,nccl-get-unique-id"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: NCCL 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
