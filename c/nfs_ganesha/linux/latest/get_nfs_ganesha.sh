#!/bin/bash
# nfs-ganesha（NFS-Ganesha，LGPL-3.0）用户态 NFSv3/v4/v4.1 服务器源码编译。
#
# 上游：https://github.com/nfs-ganesha/nfs-ganesha
# 固定版本：V16.0（libntirpc 子模块 v16.0，libkmip 子模块 ceph-main 固定 commit）
# 构建方式：CMake（src/CMakeLists.txt），上游 COMPILING_HOWTO.txt 说明用
#   `git clone --recursive ...; cmake .../src; make install`。
#
# 参数选择：
#   -DBUILD_CONFIG=vfs_only 只编本地文件系统相关 FSAL（VFS/MEM/NULL/PROXY_V3），
#     再显式关掉 LUSTRE/CEPH/GPFS/KVSFS/GLUSTER/RGW/SAUNAFS/LIZARDFS/PROXY_V4/XFS，
#     避免为了这些后端去装 ceph/gluster/ibverbs 等重量级依赖。
#   -DALLOCATOR=libc 避免依赖 jemalloc/tcmalloc（上游 64 位默认 jemalloc）。
#   -DUSE_GSS=ON           使用 libkrb5（RPCSEC_GSS）
#   -DUSE_DBUS=ON          libdbus-1
#   -DUSE_NFSIDMAP=ON      libnfsidmap
#   -DUSE_CAPS=ON          libcap
#   -DUSE_SELINUX=OFF      不需要 SELinux 策略包
#   -DUSE_MONITORING=OFF / -DUSE_RADOS_RECOV=OFF / -DRADOS_URLS=OFF / -DUSE_UNWIND=OFF
#   liburcu（find_library(LIBURCU_LIB urcu-bp) 缺失会 FATAL）必须安装 liburcu-dev。
#
# 产物：nfs-ganesha-16.0-linux-x64.tar.gz，保留 stage 的 usr/ 树
#   （usr/bin/ganesha.nfsd、usr/lib/.../ganesha/libfsal*.so、libntirpc 等）。
set -euo pipefail

NFS_GANESHA_REF="${NFS_GANESHA_REF:-V16.0}"
NFS_GANESHA_GIT_URL="${NFS_GANESHA_GIT_URL:-https://github.com/nfs-ganesha/nfs-ganesha.git}"
NFS_GANESHA_PREFIX="${NFS_GANESHA_PREFIX:-/usr}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_nfs_ganesha_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/nfs-ganesha"
BUILD_DIR="$WORK_DIR/build"
STAGE_DIR="$WORK_DIR/stage"

gh_die() { echo "FATAL: $*" >&2; exit 1; }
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
    build-essential cmake pkg-config git ca-certificates \
    bison flex python3 python3-dev \
    libssl-dev libkrb5-dev libdbus-1-dev libnfsidmap-dev \
    libcap-dev liburcu-dev libacl1-dev libjemalloc-dev \
    libblkid-dev uuid-dev libedit-dev libjansson-dev libunwind-dev
for p in cmake make gcc g++ pkg-config git; do
    command -v "$p" >/dev/null 2>&1 || gh_die "缺少构建工具 $p"
done
cmake --version | sed -n '1p'

echo "==== 2. 取源码与子模块 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$BUILD_DIR" "$STAGE_DIR"
if ! git clone --quiet --depth=1 --branch "$NFS_GANESHA_REF" "$NFS_GANESHA_GIT_URL" "$SRC_DIR" \
        >"$LOG_DIR/git-clone.log" 2>&1; then
    tail -n 40 "$LOG_DIR/git-clone.log" || true
    gh_die "git clone 失败：$NFS_GANESHA_GIT_URL @ $NFS_GANESHA_REF"
fi
cd "$SRC_DIR"
# 子模块 libntirpc / libkmip 固定 commit，必须初始化（libntirpc 自身还有 monitoring 子模块）
if ! git submodule update --init --recursive >"$LOG_DIR/submodule.log" 2>&1; then
    tail -n 60 "$LOG_DIR/submodule.log" || true
    gh_die "git submodule update 失败"
fi
git submodule status | tee "$LOG_DIR/submodule-status.txt"
if grep -q '^-' "$LOG_DIR/submodule-status.txt"; then
    gh_die "存在未初始化的子模块"
fi
GIT_COMMIT="$(git rev-parse HEAD)"
TAG="$(git describe --tags --exact-match HEAD 2>/dev/null || echo "$NFS_GANESHA_REF")"
VERSION="${TAG#V}"
log "nfs-ganesha $TAG commit=$GIT_COMMIT  libntirpc=$(git -C src/libntirpc describe --tags --always 2>/dev/null || echo unknown)"

echo "==== 3. CMake configure ===="
cmake -S "$SRC_DIR/src" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$NFS_GANESHA_PREFIX" \
    -DBUILD_CONFIG=vfs_only \
    -DALLOCATOR=libc \
    -DUSE_FSAL_VFS=ON \
    -DUSE_FSAL_MEM=ON \
    -DUSE_FSAL_NULL=ON \
    -DUSE_FSAL_PROXY_V3=ON \
    -DUSE_FSAL_PROXY_V4=OFF \
    -DUSE_FSAL_LUSTRE=OFF \
    -DUSE_FSAL_LIZARDFS=OFF \
    -DUSE_FSAL_KVSFS=OFF \
    -DUSE_FSAL_CEPH=OFF \
    -DUSE_FSAL_GPFS=OFF \
    -DUSE_FSAL_XFS=OFF \
    -DUSE_FSAL_GLUSTER=OFF \
    -DUSE_FSAL_RGW=OFF \
    -DUSE_FSAL_SAUNAFS=OFF \
    -DUSE_GSS=ON \
    -DUSE_DBUS=ON \
    -DUSE_NFSIDMAP=ON \
    -DUSE_CAPS=ON \
    -DUSE_SELINUX=OFF \
    -DUSE_ADMIN_TOOLS=OFF \
    -DUSE_GUI_ADMIN_TOOLS=OFF \
    -DUSE_MAN_PAGE=OFF \
    -DUSE_MONITORING=OFF \
    -DUSE_RADOS_RECOV=OFF \
    -DRADOS_URLS=OFF \
    -DUSE_UNWIND=OFF \
    -DUSE_NFS_RDMA=OFF \
    -DUSE_CB_SIMULATOR=OFF \
    -DUSE_GRPC=OFF \
    -DUSE_CUNIT=OFF \
    -DUSE_GTEST=OFF \
    >"$LOG_DIR/cmake-configure.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/cmake-configure.log"
    gh_die "cmake configure 失败"
}
grep -E '^(USE_FSAL_(VFS|MEM|NULL|PROXY_V3|PROXY_V4|LUSTRE|CEPH|GPFS|XFS|GLUSTER|RGW|KVSFS|LIZARDFS|SAUNAFS)|USE_(GSS|DBUS|NFSIDMAP|CAPS|SELINUX|MONITORING)|ALLOCATOR):(BOOL|STRING)=' \
    "$BUILD_DIR/CMakeCache.txt" | sort | tee "$LOG_DIR/options.txt" || true
for opt in USE_FSAL_VFS USE_FSAL_MEM USE_FSAL_NULL USE_FSAL_PROXY_V3 USE_GSS USE_DBUS USE_NFSIDMAP USE_CAPS; do
    grep -Eq "^${opt}:(BOOL|STRING)=ON$" "$BUILD_DIR/CMakeCache.txt" || gh_die "CMake 选项 ${opt} 未生效（期望 ON）"
done
echo "PASS: CMake configure 通过"

echo "==== 4. 编译 ===="
JOBS="$(nproc 2>/dev/null || echo 2)"
cmake --build "$BUILD_DIR" -j"$JOBS" >"$LOG_DIR/cmake-build.log" 2>&1 || {
    tail -n 100 "$LOG_DIR/cmake-build.log"
    gh_die "cmake build 失败"
}
echo "PASS: 编译完成（-j$JOBS），末尾几行："
tail -n 5 "$LOG_DIR/cmake-build.log" | sed 's/^/  /'

echo "==== 5. 安装到 stage 并验活 ===="
DESTDIR="$STAGE_DIR" cmake --install "$BUILD_DIR" >"$LOG_DIR/cmake-install.log" 2>&1 || {
    tail -n 60 "$LOG_DIR/cmake-install.log"
    gh_die "cmake install 失败"
}
find "$STAGE_DIR" -maxdepth 4 -type f | sed "s#^$STAGE_DIR##" | sort >"$LOG_DIR/stage-files.txt"
sed -n '1,60p' "$LOG_DIR/stage-files.txt"
GANESHA_BIN="$(find "$STAGE_DIR" -type f -name 'ganesha.nfsd' -print -quit)"
[ -n "$GANESHA_BIN" ] && [ -x "$GANESHA_BIN" ] || gh_die "stage 里没有 ganesha.nfsd"
LD_DIRS="$(find "$STAGE_DIR" -type f \( -name '*.so' -o -name '*.so.*' \) -printf '%h\n' | sort -u | paste -sd: -)"
FSAL_COUNT="$(find "$STAGE_DIR" -type f -name 'libfsal*.so' | wc -l | tr -d ' ')"
[ "$FSAL_COUNT" -ge 4 ] || gh_die "FSAL 共享库数量不足：$FSAL_COUNT"
find "$STAGE_DIR" -type f -name 'libfsal*.so' | sort | sed 's/^/  FSAL: /'
GEN_OUT="$(LD_LIBRARY_PATH="$LD_DIRS" "$GANESHA_BIN" -v 2>&1 || true)"
echo "$GEN_OUT" | sed 's/^/  /'
grep -q '16\.0' <<<"$GEN_OUT" || gh_die "ganesha.nfsd -v 未打印 V16.0"
if LD_LIBRARY_PATH="$LD_DIRS" ldd "$GANESHA_BIN" 2>&1 | grep 'not found' >/dev/null; then
    LD_LIBRARY_PATH="$LD_DIRS" ldd "$GANESHA_BIN" || true
    gh_die "ganesha.nfsd 存在未解析动态库"
fi
echo "PASS: ganesha.nfsd 可执行，版本 V16.0，FSAL=${FSAL_COUNT}"

echo "==== 6. 打包 ===="
PKG_NAME="nfs-ganesha-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_DIR"/. "$PKG_ROOT"/
{
    echo "name=nfs-ganesha"
    echo "version=${VERSION}"
    echo "tag=${TAG}"
    echo "commit=${GIT_COMMIT}"
    echo "allocator=libc"
    echo "fsals=VFS,MEM,NULL,PROXY_V3"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$PKG_ROOT/BUILD_INFO.txt"
TARBALL="$ART_DIR/${PKG_NAME}.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$TARBALL" "$PKG_NAME"
(cd "$ART_DIR" && sha256sum "${PKG_NAME}.tar.gz" >"${PKG_NAME}.tar.gz.sha256")
tar -tzf "$TARBALL" | sed -n '1,40p' | sed 's/^/  /'
ls -lh "$ART_DIR"
echo "PASS: 产物 ${TARBALL} ($(du -h "$TARBALL" | cut -f1))"
