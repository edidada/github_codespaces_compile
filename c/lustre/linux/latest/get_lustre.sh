#!/bin/bash
# Lustre 2.17.0（lustre/lustre-release，GPL-2.0）用户态工具与客户端库源码编译。
#
# 上游：https://github.com/lustre/lustre-release  tag v2_17_0
# 构建说明（README）：bash autogen.sh && ./configure && make
# 本 workflow 在 4 vCPU/16GB 托管 runner 上只编用户态（不编内核模块、不编服务器）：
#   --disable-modules    内核模块需要匹配当前 runner 内核的 headers，且不是用户态产物；
#                        configure 里 enable_modules=no 会强制 enable_server=no
#   --disable-server     不编服务端（mkfs.lustre/tunefs.lustre 依赖服务端，故不在产物内）
#   --disable-tests --disable-iokit --disable-doc --disable-manpages --disable-lutf --disable-mpitests
#   --disable-crypto     只编用户态不需要内核 llcrypt/fscrypt；同时规避 v2.17.0 在
#                        --disable-modules 下 LC_CONFIG_CRYPTO 仍检查 is_encrypted 的配置问题
#   --disable-strict-errors  上游 x86_64 默认加 -Wall -Werror，GCC 13 下 lnetctl.c 中
#                        仅在 HAVE_KFILND 内使用的 errmsg/valstr 会触发 unused-variable 错误
# 产物包含：lustre 客户端库 liblustreapi/liblustreapi_util、LNet 配置库 liblnetconfig、
#   lfs / lctl / lnetctl / lst / routerstat / mount.lustre / l_getidentity / llverfs /
#   lustre_rsync / llsom_sync / l_foreign_symlink 等用户态工具与头文件、pkg-config 文件。
#
# 依赖来自 debian/control（Build-Depends / Depends）：
#   autoconf automake libtool pkg-config flex bison libreadline-dev libyaml-dev
#   libnl-genl-3-dev libnl-3-dev libselinux1-dev libssl-dev libpython3-dev swig
#   libmount-dev zlib1g-dev libkeyutils-dev libaio-dev libkrb5-dev uuid-dev
#   libext2fs-dev libblkid-dev
# configure 对 libmount（mount.lustre 必需）与 libnl-genl-3（LNet netlink 配置必需）是硬依赖。
set -euo pipefail

LUSTRE_REF="${LUSTRE_REF:-v2_17_0}"
LUSTRE_GIT_URL="${LUSTRE_GIT_URL:-https://github.com/lustre/lustre-release.git}"
LUSTRE_VERSION="${LUSTRE_VERSION:-2.17.0}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_lustre_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/lustre-release"
STAGE_DIR="$WORK_DIR/stage"

lustre_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 0. 宿主环境 ===="
uname -a
if [ -r /etc/os-release ]; then
    sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
fi
echo "bash: $BASH_VERSION  gcc: $(gcc --version | sed -n '1p')  nproc: $(nproc)"
df -h / | tail -1

echo "==== 1. 安装依赖（Ubuntu 24.04）===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq \
    build-essential autoconf automake libtool libtool-bin pkg-config \
    flex bison make python3 python3-dev swig \
    libreadline-dev libyaml-dev libnl-genl-3-dev libnl-3-dev \
    libselinux1-dev libssl-dev libmount-dev libblkid-dev zlib1g-dev \
    libkeyutils-dev libaio-dev libkrb5-dev uuid-dev libext2fs-dev \
    libxml2-dev gettext
for p in autoconf automake libtoolize pkg-config flex bison make gcc git swig; do
    command -v "$p" >/dev/null 2>&1 || lustre_die "缺少构建工具 $p"
done
pkg-config --modversion libnl-genl-3.0
pkg-config --modversion mount

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$STAGE_DIR"

echo "==== 2. 取源码 ===="
if ! git clone --quiet --depth=1 --branch "$LUSTRE_REF" "$LUSTRE_GIT_URL" "$SRC_DIR" \
        >"$LOG_DIR/git-clone.log" 2>&1; then
    tail -n 40 "$LOG_DIR/git-clone.log" || true
    lustre_die "git clone 失败：$LUSTRE_GIT_URL @ $LUSTRE_REF"
fi
cd "$SRC_DIR"
GIT_COMMIT="$(git rev-parse HEAD)"
TAG="$(git describe --tags --exact-match HEAD 2>/dev/null || echo "$LUSTRE_REF")"
log "lustre $TAG commit=$GIT_COMMIT"

# v2.17.0 的 LC_CONFIG_CRYPTO 在 enable_modules=no 时仍会走内核编译测试结果宏
# （LB2_MSG_LINUX_TEST_RESULT），而 LB_KABI_CHECKS 已被跳过，导致 configure 报
# "No matching source for the is_encrypted test"。配合 --disable-crypto 让该分支
# 在 enable_crypto=no 时直接关闭 crypto，不进入 in-kernel fscrypt 检查。
python3 - "$SRC_DIR/config/lustre-core.m4" <<'PY'
import pathlib
import sys

p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'AS_IF([test "x$enable_crypto" = xin-kernel -o "x$enable_modules" = xno -a "x$enable_dist" = xno], ['
new = 'AS_IF([test "x$enable_crypto" = xin-kernel -o "x$enable_crypto" = xyes -a "x$enable_modules" = xno -a "x$enable_dist" = xno], ['
if old not in s:
    raise SystemExit(f"未找到 LC_CONFIG_CRYPTO 条件: {p}")
p.write_text(s.replace(old, new, 1))
print("patched", p)
PY

echo "==== 3. autogen.sh ===="
if ! bash ./autogen.sh >"$LOG_DIR/autogen.log" 2>&1; then
    tail -n 80 "$LOG_DIR/autogen.log" || true
    lustre_die "autogen.sh 失败"
fi
[ -x ./configure ] || lustre_die "autogen.sh 未生成 configure"
echo "PASS: autogen 完成"

echo "==== 4. configure（用户态 only）===="
# --disable-modules 时上游 LB_CONFIG_MODULES 不会执行 LB_KABI_CHECKS 中的
# UAPI include 设置（-I$PWD/lnet/include/uapi -I$PWD/lustre/include/uapi），
# 用户态 libcfs/lustre 编译找不到 linux/lnet/lnet-types.h 与
# linux/lustre/lustre_ver.h，这里显式补上。
if ! CPPFLAGS="-I$SRC_DIR/lnet/include/uapi -I$SRC_DIR/lustre/include/uapi ${CPPFLAGS:-}" \
        ./configure --prefix=/usr \
        --disable-modules \
        --disable-server \
        --disable-tests \
        --disable-iokit \
        --disable-doc \
        --disable-manpages \
        --disable-lutf \
        --disable-mpitests \
        --disable-crypto \
        --disable-strict-errors \
        >"$LOG_DIR/configure.log" 2>&1; then
    tail -n 120 "$LOG_DIR/configure.log" || true
    lustre_die "configure 失败"
fi
grep -E '^checking whether to build|^checking for libmount|enable_(modules|server|utils|tests)|with_libmount' \
    "$LOG_DIR/configure.log" | sed -n '1,40p' | tee "$LOG_DIR/configure-options.txt" || true
grep -q 'enable_modules.*no' "$LOG_DIR/configure-options.txt" || true
echo "PASS: configure 完成"

echo "==== 5. 编译 ===="
JOBS="$(nproc 2>/dev/null || echo 2)"
if ! make -j"$JOBS" >"$LOG_DIR/make.log" 2>&1; then
    echo "---- make.log 末尾 150 行 ----"
    tail -n 150 "$LOG_DIR/make.log" || true
    lustre_die "make 失败"
fi
echo "PASS: 编译完成（-j$JOBS）"
tail -n 6 "$LOG_DIR/make.log" | sed 's/^/  /'

echo "==== 6. 安装到 stage ===="
if ! make install DESTDIR="$STAGE_DIR" >"$LOG_DIR/make-install.log" 2>&1; then
    echo "---- make-install.log 末尾 120 行 ----"
    tail -n 120 "$LOG_DIR/make-install.log" || true
    lustre_die "make install 失败"
fi
find "$STAGE_DIR" -maxdepth 4 -type f | sed "s#^$STAGE_DIR##" | sort >"$LOG_DIR/stage-files.txt"
sed -n '1,100p' "$LOG_DIR/stage-files.txt" | sed 's/^/  /'
echo "PASS: 安装到 stage 完成，文件数 $(wc -l <"$LOG_DIR/stage-files.txt")"

echo "==== 7. 冒烟验证 ===="
LD_DIRS="$(find "$STAGE_DIR" -type f -name '*.so*' -printf '%h\n' | sort -u | paste -sd: -)"
LFS_BIN="$(find "$STAGE_DIR" -type f -name lfs | sort | sed -n '1p')"
LCTL_BIN="$(find "$STAGE_DIR" -type f -name lctl | sort | sed -n '1p')"
MOUNT_BIN="$(find "$STAGE_DIR" -type f -name mount.lustre | sort | sed -n '1p')"
for pair in "lfs:$LFS_BIN" "lctl:$LCTL_BIN" "mount.lustre:$MOUNT_BIN"; do
    name="${pair%%:*}"
    bin="${pair#*:}"
    [ -n "$bin" ] && [ -x "$bin" ] || lustre_die "stage 缺少可执行文件 $name"
    echo "  $name -> ${bin#"$STAGE_DIR"}"
done
LCTL_OUT="$(LD_LIBRARY_PATH="$LD_DIRS" timeout 10 "$LCTL_BIN" --version 2>&1 || true)"
echo "$LCTL_OUT" | sed -n '1,3p' | sed 's/^/  lctl --version: /'
grep -q '2\.17' <<<"$LCTL_OUT" || lustre_die "lctl --version 未包含 2.17"
MOUNT_OUT="$(LD_LIBRARY_PATH="$LD_DIRS" timeout 10 "$MOUNT_BIN" --version 2>&1 || true)"
echo "$MOUNT_OUT" | sed -n '1,4p' | sed 's/^/  mount.lustre --version: /'
grep -q '2\.17' <<<"$MOUNT_OUT" || lustre_die "mount.lustre --version 未包含 2.17"
SO_COUNT="$(find "$STAGE_DIR" -type f -name 'liblustreapi*.so*' | wc -l | tr -d ' ')"
[ "$SO_COUNT" -ge 1 ] || lustre_die "缺少 liblustreapi 共享库"
for b in lfs lctl mount.lustre; do
    bin="$(find "$STAGE_DIR" -type f -name "$b" | sort | sed -n '1p')"
    if LD_LIBRARY_PATH="$LD_DIRS" ldd "$bin" 2>&1 | grep 'not found' >/dev/null; then
        LD_LIBRARY_PATH="$LD_DIRS" ldd "$bin" || true
        lustre_die "$b 存在未解析动态库"
    fi
done
find "$STAGE_DIR" -type f -name 'liblustreapi*.so*' | sort | sed 's/^/  LIB: /'
[ -f "$STAGE_DIR/usr/lib/libllustreapi.pc" ] || find "$STAGE_DIR" -name 'lustre*.pc' | sort | sed 's/^/  PC: /'
echo "PASS: Lustre 用户态库与工具验证通过"

echo "==== 8. 打包 ===="
PKG_NAME="lustre-${LUSTRE_VERSION}-linux-x64-userland"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_DIR"/. "$PKG_ROOT"/
{
    echo "name=lustre"
    echo "version=${LUSTRE_VERSION}"
    echo "tag=${TAG}"
    echo "commit=${GIT_COMMIT}"
    echo "scope=userland-client (modules/server/tests disabled)"
    echo "build_options=--disable-modules --disable-server --disable-tests --disable-iokit --disable-doc --disable-manpages --disable-lutf --disable-mpitests --disable-crypto --disable-strict-errors"
    echo "components=lfs,lctl,lnetctl,lst,routerstat,mount.lustre,l_getidentity,llverfs,lustre_rsync,liblustreapi,liblnetconfig"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$PKG_ROOT/BUILD_INFO.txt"
TARBALL="$ART_DIR/${PKG_NAME}.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$TARBALL" "$PKG_NAME"
(cd "$ART_DIR" && sha256sum "${PKG_NAME}.tar.gz" >"${PKG_NAME}.tar.gz.sha256")
ls -lh "$ART_DIR"
echo "PASS: 产物 ${TARBALL} ($(du -h "$TARBALL" | cut -f1))"
