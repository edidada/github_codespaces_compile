#!/bin/bash
# NebulaGraph（vesoft-inc/nebula，分布式开源图数据库）Linux x86_64 源码编译。
#
# 上游构建入口：CMake（Release）+ 预编译 third-party（v3.3）：
#   1. 从 GitHub Release 下载 vesoft-third-party 3.3 预编译包
#      （libc 2.39 / GCC 12.3 / C++11 ABI，对应 ubuntu-24.04 宿主），
#      解压后用 -DNEBULA_THIRDPARTY_ROOT 指给 CMake，绕过上游
#      install-third-party.sh 默认走 oss-cdn.nebula-graph.com.cn（会 403）。
#   2. 必须强制 Boost 用 third-party 自带的 1.76：
#      Ubuntu 24.04 系统里若存在 Boost 1.83，CMake 的 config 模式会优先选中
#      系统头文件，却链接 third-party 的 1.76 静态库，头/库版本不一致。
#      加 -DBoost_NO_BOOST_CMAKE=ON -DBOOST_ROOT=<tp> -DBoost_INCLUDE_DIR=<tp>/include。
#   3. 只构建 daemons + tools（ENABLE_TESTING=OFF、ENABLE_CONSOLE_COMPILATION=OFF），
#      Release 不带调试信息（否则单个二进制数 GB，runner 磁盘装不下）；
#      GCC 13 对新代码会报额外 warning，关掉 ENABLE_WERROR。
#   4. 链接器用 lld：bfd 链接 graphd/storaged 慢且吃内存，lld 更快更省内存。
#   5. 并行度默认 -j4（托管 runner 4 核 / 16 GB + 8 GB swap），
#      产物做 ldd 缺失库检查 + 三个 daemon 的 --version 验活，最后打包 tar.gz。
set -euo pipefail

NEBULA_GIT_URL="${NEBULA_GIT_URL:-https://github.com/vesoft-inc/nebula.git}"
NEBULA_REF="${NEBULA_REF:-}"
NEBULA_JOBS="${NEBULA_JOBS:-4}"
NEBULA_TP_VERSION="${NEBULA_TP_VERSION:-3.3}"
NEBULA_TP_ASSET="${NEBULA_TP_ASSET:-vesoft-third-party-3.3-x86_64-libc-2.39-gcc-12.3.0-abi-11.sh}"
NEBULA_USE_LINKER="${NEBULA_USE_LINKER:-lld}"

NAME='nebula'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/nebula"
BUILD_DIR="$WORK_DIR/build"
TP_ROOT="$WORK_DIR/thirdparty"
STAGE_DIR="$WORK_DIR/stage/usr/local/nebula"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
gcc --version | sed -n '1p'
cmake --version | sed -n '1p'
df -h / | sed -n '1,2p'

echo "==== 1. 安装构建依赖 ===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends \
    build-essential cmake git curl ca-certificates xz-utils lld binutils
sudo apt-get clean
for p in gcc g++ cmake make git curl xz tar ld; do
    command -v "$p" >/dev/null 2>&1 || die "缺少构建工具 $p"
done
if [ "$NEBULA_USE_LINKER" = "lld" ]; then
    command -v ld.lld >/dev/null 2>&1 || die "缺少 ld.lld（NEBULA_USE_LINKER=lld）"
fi

echo "==== 2. 解析版本并取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$NEBULA_REF" ]; then
    # 取最新的稳定 release tag（vX.Y.Z，过滤 rc/beta 等预发布 tag）
    NEBULA_REF="$(git ls-remote --tags "$NEBULA_GIT_URL" 2>/dev/null \
        | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\(\.[0-9][0-9]*\)*\)$#\1#p' \
        | sort -V | tail -n 1)"
    [ -n "$NEBULA_REF" ] || die "无法从 $NEBULA_GIT_URL 解析最新稳定 tag，可用 NEBULA_REF 显式指定"
fi
log "NEBULA_REF = $NEBULA_REF"
VER="${NEBULA_REF#v}"

git -c core.autocrlf=false clone --quiet --depth=1 --branch "$NEBULA_REF" "$NEBULA_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：$NEBULA_GIT_URL @ $NEBULA_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT  version=$VER"
[ -f "$SRC_DIR/CMakeLists.txt" ] || die "源码目录缺少 CMakeLists.txt"

CMAKE_TP_VERSION="$(sed -n 's/^set(NEBULA_THIRDPARTY_VERSION[[:space:]]*"\([^"]*\)").*/\1/p' \
    "$SRC_DIR/cmake/nebula/ThirdPartyConfig.cmake" | sed -n '1p')"
log "CMake ThirdPartyConfig 版本 = ${CMAKE_TP_VERSION:-unknown}，脚本使用 = $NEBULA_TP_VERSION"
if [ -n "$CMAKE_TP_VERSION" ] && [ "$CMAKE_TP_VERSION" != "$NEBULA_TP_VERSION" ]; then
    die "上游 third-party 版本变为 $CMAKE_TP_VERSION，请同步更新 NEBULA_TP_VERSION / NEBULA_TP_ASSET"
fi

echo "==== 3. 安装 third-party 预编译包 ===="
TP_URL="https://github.com/vesoft-inc/nebula-third-party/releases/download/v${NEBULA_TP_VERSION}/${NEBULA_TP_ASSET}"
log "下载 $TP_URL"
curl -fL --retry 3 --retry-delay 3 -o "$WORK_DIR/$NEBULA_TP_ASSET" "$TP_URL" \
    || die "third-party 预编译包下载失败"
ls -lh "$WORK_DIR/$NEBULA_TP_ASSET"
bash "$WORK_DIR/$NEBULA_TP_ASSET" --prefix="$TP_ROOT" \
    || die "third-party 解压安装失败"
rm -f "$WORK_DIR/$NEBULA_TP_ASSET"
[ -f "$TP_ROOT/version-info" ] || die "third-party 安装后缺少 version-info"
cat "$TP_ROOT/version-info" | sed 's/^/  /'
[ -x "$TP_ROOT/bin/bison" ] && [ -x "$TP_ROOT/bin/flex" ] || die "third-party 缺少 bison/flex"
export PATH="$TP_ROOT/bin:$PATH"

echo "==== 4. CMake 配置 ===="
cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DNEBULA_BUILD_VERSION="$VER" \
    -DNEBULA_THIRDPARTY_ROOT="$TP_ROOT" \
    -DCMAKE_INSTALL_PREFIX="$STAGE_DIR" \
    -DENABLE_TESTING=OFF \
    -DENABLE_CONSOLE_COMPILATION=OFF \
    -DENABLE_WERROR=OFF \
    -DENABLE_CCACHE=OFF \
    -DENABLE_BREAKPAD=OFF \
    -DENABLE_COMPRESSED_DEBUG_INFO=OFF \
    -DENABLE_CREATE_GIT_HOOKS=OFF \
    -DBoost_NO_BOOST_CMAKE=ON \
    -DBOOST_ROOT="$TP_ROOT" \
    -DBoost_INCLUDE_DIR="$TP_ROOT/include" \
    -DNEBULA_USE_LINKER="$NEBULA_USE_LINKER" \
    >"$LOG_DIR/configure.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/configure.log"
    die "CMake configure 失败"
}
grep -E 'Found Boost|NEBULA_THIRDPARTY_ROOT|NEBULA_BUILD_VERSION|NEBULA_USE_LINKER|HOST_SYSTEM_VER|Configuring done|Generating done' \
    "$LOG_DIR/configure.log" | sed 's/^/  /' || true
grep -q 'Build info of nebula third party' "$LOG_DIR/configure.log" \
    || die "configure 未使用指定 NEBULA_THIRDPARTY_ROOT"
grep -q 'Configuring done' "$LOG_DIR/configure.log" || die "configure 未正常完成"
echo "PASS: CMake 配置完成"

echo "==== 5. 编译（Release，-j${NEBULA_JOBS}）===="
build_start="$(date -u +%s)"
set +e
cmake --build "$BUILD_DIR" -j "$NEBULA_JOBS" >"$LOG_DIR/build.log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
build_seconds=$((build_end - build_start))
echo "INFO: build exit=${build_rc} elapsed=${build_seconds}s"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'
if [ "$build_rc" -ne 0 ]; then
    tail -n 160 "$LOG_DIR/build.log"
    die "编译失败（exit=${build_rc}）"
fi
tail -n 20 "$LOG_DIR/build.log" | sed 's/^/  /' || true
echo "PASS: 编译完成，耗时 ${build_seconds}s"

echo "==== 6. 安装到 staging ===="
rm -rf "$STAGE_DIR"
cmake --install "$BUILD_DIR" >"$LOG_DIR/install.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/install.log"
    die "cmake --install 失败"
}
# db_dump 上游没有写 install() 规则，直接从构建目录补进 bin
[ -x "$BUILD_DIR/bin/db_dump" ] || die "构建目录缺少 db_dump"
cp -a "$BUILD_DIR/bin/db_dump" "$STAGE_DIR/bin/db_dump"
for b in nebula-graphd nebula-metad nebula-storaged db_dump db_upgrader meta_dump; do
    [ -x "$STAGE_DIR/bin/$b" ] || die "staging 缺少可执行文件 $b"
done
ls -lh "$STAGE_DIR/bin" | sed 's/^/  /'
du -sh "$STAGE_DIR" | sed 's/^/  /'

echo "==== 7. 产物验活（ldd + --version）===="
for b in nebula-graphd nebula-metad nebula-storaged db_dump db_upgrader meta_dump; do
    ldd_out="$(ldd "$STAGE_DIR/bin/$b" 2>&1 || true)"
    if printf '%s\n' "$ldd_out" | grep -q 'not found'; then
        printf '%s\n' "$ldd_out"
        die "$b 存在缺失的动态库"
    fi
done
echo "PASS: 所有二进制 ldd 无缺失库"

for b in nebula-graphd nebula-metad nebula-storaged; do
    ver_out="$("$STAGE_DIR/bin/$b" --version 2>&1 || true)"
    printf '%s\n' "$ver_out" | sed -n '1,4p' | sed 's/^/  /'
    printf '%s\n' "$ver_out" | grep -q "$VER" \
        || die "$b --version 未输出版本号 $VER"
    echo "PASS: $b --version 正常"
done

for t in db_dump db_upgrader meta_dump; do
    help_out="$("$STAGE_DIR/bin/$t" --help 2>&1 || true)"
    printf '%s\n' "$help_out" | sed -n '1,2p' | sed 's/^/  /'
    [ -n "$help_out" ] || die "$t --help 无输出"
done
echo "PASS: tools --help 可执行"

echo "==== 8. 归档 ===="
PKG_PARENT="$WORK_DIR/package"
PKG_NAME="nebula-graph-${VER}-linux-x64"
PKG_ROOT="$PKG_PARENT/$PKG_NAME"
rm -rf "$PKG_PARENT"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_DIR/." "$PKG_ROOT/"
mkdir -p "$PKG_ROOT/logs" "$PKG_ROOT/data" "$PKG_ROOT/pids"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md" 2>/dev/null || true

cat >"$PKG_ROOT/VERSION.txt" <<EOF
project=vesoft-inc/nebula (NebulaGraph)
repo=${NEBULA_GIT_URL}
ref=${NEBULA_REF}
commit=${COMMIT}
version=${VER}
build_type=Release
thirdparty=${NEBULA_TP_VERSION} (${NEBULA_TP_ASSET})
compiler=$(gcc --version | sed -n '1p')
cmake=$(cmake --version | sed -n '1p')
linker=${NEBULA_USE_LINKER}
jobs=${NEBULA_JOBS}
build_seconds=${build_seconds}
smoke=ldd 无缺失库 + nebula-graphd/metad/storaged --version + tools --help
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

printf 'version=%s\nref=%s\ncommit=%s\n' "$VER" "$NEBULA_REF" "$COMMIT" >"$ART_DIR/revision.txt"
cp "$PKG_ROOT/VERSION.txt" "$ART_DIR/build-info.txt"
printf '%s\n' "$VER" >"$ART_DIR/version.txt"

tar -czf "$ART_DIR/${PKG_NAME}.tar.gz" -C "$PKG_PARENT" "$PKG_NAME"
rm -rf "$PKG_PARENT"
( cd "$ART_DIR" && sha256sum -- "${PKG_NAME}.tar.gz" version.txt revision.txt build-info.txt > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: NebulaGraph ${VER} 构建完成（commit=${COMMIT}）"
