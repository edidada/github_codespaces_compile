#!/bin/bash
# DAOS v2.8.1（Extreme-Scale Distributed Storage）Linux x64 源码编译。
#
# 上游：https://github.com/daos-stack/daos  tag v2.8.1
# 构建方式按上游 utils/docker/Dockerfile.ubuntu（Ubuntu 24.04）：
#   1) 系统依赖取自 utils/scripts/install-ubuntu.sh（去掉 Java/Maven/Ruby/valgrind
#      等仅用于打包/测试的包；保留 pandoc，因为 pmdk 依赖构建固定 DOC=y 生成 man 手册）。
#   2) Python venv 安装 requirements-build.txt（scons/ninja/meson/distro/pyelftools/uv/hatchling）。
#   3) scons --build-deps=only --jobs 4 PREFIX=/opt/daos TARGET_TYPE=release
#      在本机构建 argobots/pmdk/isal/isal_crypto/spdk/libfabric/mercury/ucx/protobuf-c 等
#      第三方依赖并安装到 /opt/daos；随后删除 build/ 与源码包 *.gz 节省磁盘。
#   4) scons --jobs 4 install PREFIX=/opt/daos COMPILER=gcc BUILD_TYPE=release \
#        TARGET_TYPE=release FIRMWARE_MGMT=1 MPI_PKG=any
#      安装 daos_server/daos_agent/dmg/daos 与 libdaos 等共享库到 /opt/daos。
#   5) 冒烟：daos_server/daos_agent/dmg/daos version 均包含 2.8.1，ldd 无未解析库。
#   6) 打包整个 /opt/daos 为 daos-2.8.1-linux-x64.tar.gz（解压到 /opt/daos 即可，
#      二进制 RPATH 固定指向 /opt/daos/lib64）。
#
# 构建需要 Go >= 1.21（src/control/go.mod 要求 toolchain go1.23.0），workflow 用
# actions/setup-go 1.23.x 准备；脚本内若检测不到或版本过旧，会下载 go1.23.12 兜底。
set -euo pipefail

DAOS_REF="${DAOS_REF:-v2.8.1}"
DAOS_GIT_URL="${DAOS_GIT_URL:-https://github.com/daos-stack/daos.git}"
DAOS_PREFIX="${DAOS_PREFIX:-/opt/daos}"
GO_FALLBACK_VERSION="${GO_FALLBACK_VERSION:-1.23.12}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_daos_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/daos"
VENV_DIR="$WORK_DIR/venv"
DEPS_JOBS="${DEPS_JOBS:-4}"
BUILD_JOBS="${BUILD_JOBS:-4}"

daos_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 0. 宿主环境 ===="
uname -a
if [ -r /etc/os-release ]; then
    sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
fi
echo "bash: $BASH_VERSION  gcc: $(gcc --version | sed -n '1p')  cmake: $(cmake --version | sed -n '1p')  nproc: $(nproc)"
df -h / | tail -1

echo "==== 1. 安装依赖（Ubuntu 24.04）===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq \
    autoconf build-essential clang clang-format cmake curl fdupes git \
    kmod libaio-dev libasan6 libboost-dev libcapstone-dev libcmocka-dev \
    libcunit1-dev libdaxctl-dev libfuse3-dev libhwloc-dev libibverbs-dev \
    libipmctl-dev libjson-c-dev liblz4-dev libndctl-dev libncurses-dev \
    libnuma-dev libopenmpi-dev libpci-dev libprotobuf-c-dev libpsm2-dev \
    librdmacm-dev libssl-dev libtool-bin libunwind-dev libyaml-dev \
    locales nasm numactl pandoc patchelf pciutils pkg-config python3-dev \
    python3-venv sudo uuid-dev yasm
for p in gcc g++ make cmake pkg-config git python3 curl; do
    command -v "$p" >/dev/null 2>&1 || daos_die "缺少构建工具 $p"
done

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
sudo rm -rf "$DAOS_PREFIX"
sudo mkdir -p "$DAOS_PREFIX"
sudo chown "$(id -u):$(id -g)" "$DAOS_PREFIX"

echo "==== 2. 准备 Go 工具链 ===="
go_version() {
    command -v go >/dev/null 2>&1 || return 0
    go version 2>/dev/null | sed -n 's/.* go\([0-9][0-9.]*\).*/\1/p'
}
go_ok() {
    local v major minor
    v="$(go_version)"
    [ -n "$v" ] || return 1
    IFS=. read -r major minor _ <<<"$v"
    [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 21 ]; }
}
if ! go_ok; then
    log "当前 Go='$(go_version)'，下载 go${GO_FALLBACK_VERSION} 兜底"
    mkdir -p "$WORK_DIR/toolchains"
    curl -fsSL "https://go.dev/dl/go${GO_FALLBACK_VERSION}.linux-amd64.tar.gz" \
        -o "$WORK_DIR/toolchains/go.tgz" || daos_die "下载 Go ${GO_FALLBACK_VERSION} 失败"
    tar -C "$WORK_DIR/toolchains" -xzf "$WORK_DIR/toolchains/go.tgz"
    export PATH="$WORK_DIR/toolchains/go/bin:$PATH"
fi
go_ok || daos_die "go 不可用或版本低于 1.21"
log "go version: $(go version)"
echo "PASS: Go 工具链就绪"

echo "==== 3. 取 DAOS 源码（含 raft 子模块）===="
if ! git clone --quiet --depth=1 --branch "$DAOS_REF" "$DAOS_GIT_URL" "$SRC_DIR" \
        >"$LOG_DIR/git-clone.log" 2>&1; then
    tail -n 40 "$LOG_DIR/git-clone.log" || true
    daos_die "git clone 失败：$DAOS_GIT_URL @ $DAOS_REF"
fi
cd "$SRC_DIR"
if ! git submodule update --init --recursive --depth=1 >"$LOG_DIR/submodule.log" 2>&1; then
    tail -n 60 "$LOG_DIR/submodule.log" || true
    daos_die "git submodule update 失败"
fi
GIT_COMMIT="$(git rev-parse HEAD)"
TAG="$(git describe --tags --exact-match HEAD 2>/dev/null || echo "$DAOS_REF")"
VERSION="$(tr -d '[:space:]' < "$SRC_DIR/VERSION")"
log "daos $TAG commit=$GIT_COMMIT VERSION=$VERSION"
[ -n "$VERSION" ] || daos_die "VERSION 文件为空"

echo "==== 4. Python venv + 构建工具 ===="
python3 -m venv "$VENV_DIR"
# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"
python -m pip install --no-cache-dir --quiet --upgrade pip
python -m pip install --no-cache-dir --quiet -r "$SRC_DIR/requirements-build.txt"
for t in scons ninja meson; do
    command -v "$t" >/dev/null 2>&1 || daos_die "venv 缺少构建工具 $t"
done
scons --version | sed -n '1,3p'
echo "PASS: Python 构建工具就绪"

echo "==== 5. 构建并安装第三方依赖（--build-deps=only）===="
cd "$SRC_DIR"
df -h / | tail -1
if ! scons --build-deps=only --jobs "$DEPS_JOBS" PREFIX="$DAOS_PREFIX" \
        TARGET_TYPE=release >"$LOG_DIR/deps-build.log" 2>&1; then
    echo "---- deps-build.log 末尾 120 行 ----"
    tail -n 120 "$LOG_DIR/deps-build.log" || true
    daos_die "DAOS 第三方依赖构建失败"
fi
echo "PASS: 第三方依赖构建完成，清理 build/ 与源码包"
rm -rf "$SRC_DIR/build"
find "$SRC_DIR" -maxdepth 1 -type f -name '*.gz' -delete
df -h / | tail -1
ls -la "$DAOS_PREFIX" | sed -n '1,40p'

echo "==== 6. 编译并安装 DAOS 本体 ===="
export MPI_PKG=any
if ! scons --jobs "$BUILD_JOBS" install PREFIX="$DAOS_PREFIX" COMPILER=gcc \
        BUILD_TYPE=release TARGET_TYPE=release FIRMWARE_MGMT=1 \
        >"$LOG_DIR/daos-build.log" 2>&1; then
    echo "---- daos-build.log 末尾 150 行 ----"
    tail -n 150 "$LOG_DIR/daos-build.log" || true
    daos_die "DAOS 主体编译/安装失败"
fi
echo "PASS: DAOS 主体编译安装完成"
tail -n 8 "$LOG_DIR/daos-build.log" | sed 's/^/  /'
rm -rf "$SRC_DIR/build"
df -h / | tail -1

echo "==== 7. 冒烟验证 ===="
export PATH="$DAOS_PREFIX/bin:$PATH"
export LD_LIBRARY_PATH="$DAOS_PREFIX/lib64:$DAOS_PREFIX/lib:$DAOS_PREFIX/lib64/daos_srv:$DAOS_PREFIX/lib/daos_srv${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
ls -la "$DAOS_PREFIX/bin" | sed -n '1,60p'
for b in daos_server daos_agent dmg daos; do
    [ -x "$DAOS_PREFIX/bin/$b" ] || daos_die "缺少二进制 $DAOS_PREFIX/bin/$b"
    out="$(timeout 20 "$DAOS_PREFIX/bin/$b" version 2>&1 || true)"
    echo "$out" | sed -n '1,4p' | sed "s/^/  $b version: /"
    grep -q "$VERSION" <<<"$out" || daos_die "$b version 输出未包含 $VERSION"
done
for b in daos_server daos_agent dmg daos; do
    if ldd "$DAOS_PREFIX/bin/$b" 2>&1 | grep 'not found' >/dev/null; then
        ldd "$DAOS_PREFIX/bin/$b" || true
        daos_die "$b 存在未解析动态库"
    fi
done
LIB_COUNT="$(find "$DAOS_PREFIX" -type f -name 'libdaos*.so*' | wc -l | tr -d ' ')"
[ "$LIB_COUNT" -ge 3 ] || daos_die "libdaos 共享库数量不足：$LIB_COUNT"
find "$DAOS_PREFIX" -type f -name 'libdaos*.so*' | sort | sed -n '1,30p' | sed 's/^/  LIB: /'
echo "PASS: DAOS 控制面/客户端二进制与共享库验证通过（libdaos*.so* = $LIB_COUNT）"

echo "==== 8. 打包 ===="
PKG_NAME="daos-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT/opt"
if ! cp -al "$DAOS_PREFIX" "$PKG_ROOT/opt/daos" 2>/dev/null; then
    cp -a "$DAOS_PREFIX" "$PKG_ROOT/opt/daos"
fi
{
    echo "name=daos"
    echo "version=${VERSION}"
    echo "tag=${TAG}"
    echo "commit=${GIT_COMMIT}"
    echo "install_prefix=${DAOS_PREFIX}"
    echo "components=daos_server,daos_agent,dmg,daos,libdaos,libdfs,libduns"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$PKG_ROOT/BUILD_INFO.txt"
# 清理源码与 venv 释放磁盘，再打整包
rm -rf "$SRC_DIR" "$VENV_DIR" "$WORK_DIR/toolchains"
df -h / | tail -1
TARBALL="$ART_DIR/${PKG_NAME}.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$TARBALL" "$PKG_NAME"
(cd "$ART_DIR" && sha256sum "${PKG_NAME}.tar.gz" >"${PKG_NAME}.tar.gz.sha256")
ls -lh "$ART_DIR"
echo "PASS: 产物 ${TARBALL} ($(du -h "$TARBALL" | cut -f1))"
