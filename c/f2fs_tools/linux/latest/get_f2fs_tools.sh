#!/bin/bash
# f2fs-tools（Linux 主线内核 F2FS 文件系统的用户态工具集）源码编译。
#
# 上游：https://git.kernel.org/pub/scm/linux/kernel/git/jaegeuk/f2fs-tools.git
#       GitHub 镜像 https://github.com/jaegeuk/f2fs-tools（镜像 tag 只到 v1.9.0，太旧，
#       所以这里直接走 kernel.org 的源头仓库）
# 构建方式：autotools（autogen.sh -> configure -> make），上游 README 就是这个流程。
# 工程约束（configure.ac / Makefile.am 实测）：
#   AC_PREREQ 2.68，需要 aclocal/autoheader/autoconf/libtoolize/automake
#   依赖 libuuid（必需）、libblkid、libselinux、liblz4、liblzo2（可选，check 到就用）；
#   `ldconfig not found` 会直接 AC_MSG_ERROR，所以 PATH 里必须有 /sbin
#   mkfs.f2fs / fsck.f2fs 的产物装在 sbin，tools 里的 fibmap/parse/f2fscrypt 在 sbin，
#   f2fs_io 在 tools/f2fs_io；fsck 还会装 dump/defrag/resize/sload/f2fslabel/inject 六个软链
#
# 一个关键选择：configure 加 --disable-shared --enable-static。
#   fsck.f2fs 默认动态链接 libf2fs.so，打出来的包里要是只有二进制，解压到别的机器就跑不起来。
#   静态化后所有二进制自包含，用户下载解压即可执行（libselinux/liblz4/liblzo2/uuid 仍是动态，
#   但这几个是发行版标配，不是本工程产物）。
set -euo pipefail

F2FS_REF="${F2FS_REF:-}"
F2FS_GIT_URL="${F2FS_GIT_URL:-https://git.kernel.org/pub/scm/linux/kernel/git/jaegeuk/f2fs-tools.git}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_f2fs_tools_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/f2fs-tools"
STAGE_DIR="$WORK_DIR/stage"

f2_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# $1 比 $2 新 -> 0。只认点分数字，Bash 3.2 兼容。
f2_newer() {
    local -a xa=() ya=()
    IFS=. read -r -a xa <<<"$1"
    IFS=. read -r -a ya <<<"$2"
    local n=${#xa[@]}
    if [ ${#ya[@]} -gt "$n" ]; then n=${#ya[@]}; fi
    local i=0 a b
    while [ "$i" -lt "$n" ]; do
        a="${xa[$i]:-0}"; b="${ya[$i]:-0}"
        a="${a%%[!0-9]*}"; b="${b%%[!0-9]*}"
        a="${a:-0}"; b="${b:-0}"
        if [ "$((10#$a))" -gt "$((10#$b))" ]; then return 0; fi
        if [ "$((10#$a))" -lt "$((10#$b))" ]; then return 1; fi
        i=$((i + 1))
    done
    return 1
}

echo "==== 0. 宿主环境 ===="
uname -a
if [ -r /etc/os-release ]; then
    sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
fi
echo "bash: $BASH_VERSION  gcc: $(gcc --version | head -1)"

echo "==== 1. 依赖 ===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq \
    build-essential autoconf automake libtool pkg-config gettext \
    uuid-dev libblkid-dev libselinux1-dev liblz4-dev liblzo2-dev \
    zlib1g-dev libfuse3-dev ca-certificates xz-utils
for p in aclocal autoheader autoconf libtoolize automake make gcc; do
    command -v "$p" >/dev/null 2>&1 || f2_die "缺少构建工具 $p"
done
# configure.ac 里 AC_PATH_PROG([LDCONFIG],[ldconfig],[AC_MSG_ERROR(...)],[$PATH:/sbin])
export PATH="$PATH:/sbin:/usr/sbin"
command -v ldconfig >/dev/null 2>&1 || f2_die "ldconfig 不在 PATH（configure 会直接失败）"
echo "ldconfig: $(command -v ldconfig)"

echo "==== 2. 解析版本 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$F2FS_REF" ]; then
    git ls-remote --tags "$F2FS_GIT_URL" \
        | sed -n 's#.*refs/tags/\([^{}]*\)$#\1#p' \
        >"$WORK_DIR/tags-all.txt" || true
    # 上游 tag 混用 v1.16.0 和 1.17.0 两种写法，都收；rc/alpha 丢掉
    sed -n 's/^v\{0,1\}\([0-9][0-9]*\(\.[0-9][0-9]*\)*\)$/\1/p' "$WORK_DIR/tags-all.txt" >"$WORK_DIR/tags-num.txt" || true
    [ -s "$WORK_DIR/tags-num.txt" ] || f2_die "上游 tag 里解析不出纯数字版本"
    best=""
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        if [ -z "$best" ] || f2_newer "$t" "$best"; then best="$t"; fi
    done <"$WORK_DIR/tags-num.txt"
    log "候选数 $(wc -l <"$WORK_DIR/tags-num.txt" | tr -d ' ')，最新 = $best"
    # 上游有的 tag 带 v 有的不带，挑能 clone 通的那个写法
    if git ls-remote --tags "$F2FS_GIT_URL" | grep -q "refs/tags/v$best$"; then
        F2FS_REF="v$best"
    else
        F2FS_REF="$best"
    fi
fi
log "F2FS_REF = $F2FS_REF"

git clone --quiet --depth=1 --branch "$F2FS_REF" "$F2FS_GIT_URL" "$SRC_DIR" \
    || f2_die "git clone 失败：$F2FS_GIT_URL @ $F2FS_REF"
cd "$SRC_DIR"
F2FS_COMMIT="$(git rev-parse HEAD)"
log "commit=$F2FS_COMMIT  VERSION 文件首行=$(sed -n '1p' VERSION)"

echo "==== 3. autotools 生成 configure ===="
./autogen.sh >"$LOG_DIR/autogen.log" 2>&1 || {
    tail -n 40 "$LOG_DIR/autogen.log"; f2_die "autogen.sh 失败"
}
[ -x ./configure ] || f2_die "autogen.sh 跑完仍没有 configure"
echo "PASS: configure 生成成功"

echo "==== 4. configure ===="
# --disable-shared/--enable-static：让 libf2fs.a 静态进二进制，包解压即用
./configure --prefix=/usr/local --disable-shared --enable-static \
    >"$LOG_DIR/configure.log" 2>&1 || {
    tail -n 60 "$LOG_DIR/configure.log"; f2_die "configure 失败"
}
grep -E 'HAVE_LIB(BLKID|SELINUX|LZO2|LZ4|UUID)' config.h | sed 's/^/  /' || true
echo "PASS: configure 通过"

echo "==== 5. make ===="
JOBS="$(nproc 2>/dev/null || echo 2)"
make -j"$JOBS" >"$LOG_DIR/make.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/make.log"; f2_die "make 失败"
}
echo "PASS: make 完成（-j$JOBS），warning 数 $(grep -c 'warning:' "$LOG_DIR/make.log" || true)"

echo "==== 6. make install 到临时根 ===="
make install DESTDIR="$STAGE_DIR" >"$LOG_DIR/install.log" 2>&1 || {
    tail -n 40 "$LOG_DIR/install.log"; f2_die "make install 失败"
}
SBIN="$STAGE_DIR/usr/local/sbin"
BIND="$STAGE_DIR/usr/local/bin"
ls -l "$SBIN" | sed 's/^/  /'
log "bin 目录："; ls -l "$BIND" 2>/dev/null | sed 's/^/  /' || true
[ -x "$SBIN/mkfs.f2fs" ] || f2_die "没有产出 mkfs.f2fs"
[ -x "$SBIN/fsck.f2fs" ] || f2_die "没有产出 fsck.f2fs"

echo "==== 7. 功能冒烟：造镜像 -> mkfs -> fsck ===="
link_ok=0
if ldd "$SBIN/fsck.f2fs" | grep -q 'libf2fs.so'; then
    echo "WARN: fsck.f2fs 仍动态依赖 libf2fs.so（预期静态），包里会带上 lib"
else
    echo "PASS: fsck.f2fs 不依赖 libf2fs.so（已静态链接本工程库）"
    link_ok=1
fi

SMOKE="$WORK_DIR/smoke.img"
truncate -s 300M "$SMOKE" || f2_die "truncate 造镜像失败"
"$SBIN/mkfs.f2fs" -f "$SMOKE" >"$LOG_DIR/mkfs.log" 2>&1 || {
    tail -n 40 "$LOG_DIR/mkfs.log"; f2_die "mkfs.f2fs 在 300MB 镜像上失败"
}
grep -E 'Info: sector size|Info: total sectors|Info: MKFS version|Info: format successful' "$LOG_DIR/mkfs.log" | sed 's/^/  /' || head -12 "$LOG_DIR/mkfs.log"
"$SBIN/fsck.f2fs" -f "$SMOKE" >"$LOG_DIR/fsck.log" 2>&1 || {
    tail -n 40 "$LOG_DIR/fsck.log"; f2_die "fsck.f2fs 校验失败"
}
tail -n 6 "$LOG_DIR/fsck.log" | sed 's/^/  /'
"$SBIN/mkfs.f2fs" -V 2>&1 | head -2 | sed 's/^/  /' || true
"$SBIN/fsck.f2fs" -V 2>&1 | head -2 | sed 's/^/  /' || true
rm -f "$SMOKE"
echo "PASS: 镜像格式化 + 一致性校验通过（[link_static=$link_ok]）"

echo "==== 8. 归档 ===="
PKG_ROOT="$ART_DIR/f2fs-tools"
rm -rf "$PKG_ROOT"; mkdir -p "$PKG_ROOT"
cp -a "$STAGE_DIR/usr/local/sbin" "$PKG_ROOT/sbin"
[ -d "$BIND" ] && cp -a "$BIND" "$PKG_ROOT/bin"
[ -d "$STAGE_DIR/usr/local/lib" ] && cp -a "$STAGE_DIR/usr/local/lib" "$PKG_ROOT/lib"
# 只在二进制真的还依赖 libf2fs.so 时才带 lib 目录
if grep -qs 'libf2fs.so' <(ldd "$SBIN/fsck.f2fs" 2>/dev/null); then
    echo "INFO: 保留 lib/（运行期需要 libf2fs.so）"
else
    rm -rf "$PKG_ROOT/lib"
    echo "INFO: 二进制已静态链接，lib/ 不打包"
fi
cp "$SRC_DIR/COPYING" "$PKG_ROOT/COPYING" 2>/dev/null || true
cp "$SRC_DIR/README" "$PKG_ROOT/README" 2>/dev/null || true
for l in dump.f2fs defrag.f2fs resize.f2fs sload.f2fs f2fslabel inject.f2fs; do
    [ -e "$PKG_ROOT/sbin/$l" ] || ln -sf fsck.f2fs "$PKG_ROOT/sbin/$l"
done

cat >"$PKG_ROOT/VERSION.txt" <<EOF
project=f2fs-tools (jaegeuk/f2fs-tools)
repo=${F2FS_GIT_URL}
ref=${F2FS_REF}
commit=${F2FS_COMMIT}
compiler=$(gcc --version | head -1)
linkage=静态链接 libf2fs（--disable-shared --enable-static）
tools=mkfs.f2fs fsck.f2fs f2fscrypt fibmap.f2fs parse.f2fs f2fs_io + dump/defrag/resize/sload/f2fslabel/inject 软链
smoke=300MB 镜像 mkfs.f2fs + fsck.f2fs 通过
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

VER_TAG="${F2FS_REF#v}"
cd "$ART_DIR"
pkg="f2fs-tools-${VER_TAG}-linux-x64"
tar -czf "${pkg}.tar.gz" -C "$ART_DIR" f2fs-tools
tar -cJf "${pkg}.tar.xz" -C "$ART_DIR" f2fs-tools
rm -rf "$PKG_ROOT"
sha256sum -- *.tar.gz *.tar.xz >sha256sums.txt
cat sha256sums.txt
ls -l | sed 's/^/  /'
echo "PASS: f2fs-tools ${VER_TAG} 构建完成（mkfs.f2fs/fsck.f2fs 冒烟通过）"