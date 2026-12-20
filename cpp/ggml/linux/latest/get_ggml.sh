#!/bin/bash
# ggml（ggml-org/ggml，机器学习张量库，llama.cpp 的独立张量后端项目）
# Linux x86_64 源码编译。
#
# 上游构建入口：CMake（standalone 模式，默认构建共享库 + examples）：
#   - 自动解析最新稳定 tag（vX.Y.Z，当前 v1.3.0）浅克隆；
#   - Release + Ninja，GGML_NATIVE=OFF 生成可移植 x86_64（启用 AVX/AVX2/FMA/F16C
#     等通用指令集，不绑定构建机 CPU），GGML_BUILD_TESTS=OFF 跳过庞大的测试目标，
#     GGML_BUILD_EXAMPLES=ON 构建 simple-ctx/simple-backend 等示例；
#   - cmake --install 安装 libggml*.so、头文件、ggml-config.cmake、ggml.pc；
#     examples 上游没有 install 规则，手动补进 bin/，并通过
#     CMAKE_BUILD_WITH_INSTALL_RPATH=ON + CMAKE_INSTALL_RPATH='$ORIGIN/../lib'
#     保证复制到 staging/bin 后能直接找到 staging/lib 的共享库；
#   - 冒烟：ldd 无缺失库且解析到包内 lib、simple-ctx / simple-backend 运行并
#     校验矩阵乘法输出；最后打包 tar.gz + sha256sums。
set -euo pipefail

GGML_GIT_URL="${GGML_GIT_URL:-https://github.com/ggml-org/ggml.git}"
GGML_REF="${GGML_REF:-}"
GGML_JOBS="${GGML_JOBS:-$(nproc)}"

NAME='ggml'
WORK_DIR="$PWD/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ggml"
BUILD_DIR="$WORK_DIR/build"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
gcc --version | sed -n '1p'
cmake --version | sed -n '1p'
ninja --version 2>/dev/null || true
df -h / | sed -n '1,2p'

echo "==== 1. 安装构建依赖 ===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends \
    build-essential cmake ninja-build git file ca-certificates
sudo apt-get clean
for p in gcc g++ cmake ninja git file; do
    command -v "$p" >/dev/null 2>&1 || die "缺少构建工具 $p"
done

echo "==== 2. 解析版本并取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$GGML_REF" ]; then
    # 取最新的稳定 release tag（vX.Y.Z，过滤 rc/beta 等预发布 tag）
    GGML_REF="$(git ls-remote --tags "$GGML_GIT_URL" 2>/dev/null \
        | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\(\.[0-9][0-9]*\)*\)$#\1#p' \
        | sort -V | tail -n 1)"
    [ -n "$GGML_REF" ] || die "无法从 $GGML_GIT_URL 解析最新稳定 tag，可用 GGML_REF 显式指定"
fi
log "GGML_REF = $GGML_REF"
VER="${GGML_REF#v}"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$GGML_REF" "$GGML_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：$GGML_GIT_URL @ $GGML_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT  version=$VER"
[ -f CMakeLists.txt ] || die "源码目录缺少 CMakeLists.txt"
[ -d src ] && [ -d include ] || die "源码目录结构不完整（缺少 src/ 或 include/）"

CMAKE_VER="$(sed -n 's/^set(GGML_VERSION_MAJOR[[:space:]]*\([0-9][0-9]*\)).*/\1/p' CMakeLists.txt | sed -n '1p').$(sed -n 's/^set(GGML_VERSION_MINOR[[:space:]]*\([0-9][0-9]*\)).*/\1/p' CMakeLists.txt | sed -n '1p').$(sed -n 's/^set(GGML_VERSION_PATCH[[:space:]]*\([0-9][0-9]*\)).*/\1/p' CMakeLists.txt | sed -n '1p')"
log "CMake 版本 = $CMAKE_VER，tag 版本 = $VER"
if [ -n "$CMAKE_VER" ] && [ "$CMAKE_VER" != "$VER" ]; then
    die "上游 CMake 版本 ($CMAKE_VER) 与 tag ($VER) 不一致，请检查 GGML_REF"
fi

echo "==== 3. CMake 配置（Ninja，Release）===="
STAGE_PARENT="$WORK_DIR/stage"
PKG_NAME="ggml-${VER}-linux-x64"
STAGE="$STAGE_PARENT/$PKG_NAME"
cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$STAGE" \
    -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
    -DCMAKE_INSTALL_RPATH='$ORIGIN/../lib' \
    -DGGML_NATIVE=OFF \
    -DGGML_CCACHE=OFF \
    -DGGML_BUILD_TESTS=OFF \
    -DGGML_BUILD_EXAMPLES=ON \
    >"$LOG_DIR/configure.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/configure.log"
    die "CMake configure 失败"
}
grep -E 'ggml version:|ggml commit:|Including .* backend|GGML_NATIVE|Build type|Configuring done|Generating done' \
    "$LOG_DIR/configure.log" | sed 's/^/  /' || true
grep -q "ggml version: ${VER}" "$LOG_DIR/configure.log" || die "configure 输出的 ggml version 不是 $VER"
grep -q 'Including CPU backend' "$LOG_DIR/configure.log" || die "configure 未启用 CPU 后端"
grep -q 'Configuring done' "$LOG_DIR/configure.log" || die "configure 未正常完成"
echo "PASS: CMake 配置完成"

echo "==== 4. 编译（Release，-j${GGML_JOBS}）===="
build_start="$(date -u +%s)"
set +e
cmake --build "$BUILD_DIR" -j "$GGML_JOBS" >"$LOG_DIR/build.log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
build_seconds=$((build_end - build_start))
echo "INFO: build exit=${build_rc} elapsed=${build_seconds}s"
tail -n 25 "$LOG_DIR/build.log" | sed 's/^/  /' || true
[ "$build_rc" -eq 0 ] || die "编译失败（exit=${build_rc}）"
echo "PASS: 编译完成，耗时 ${build_seconds}s"

echo "==== 5. 安装到 staging ===="
rm -rf "$STAGE_PARENT"
cmake --install "$BUILD_DIR" >"$LOG_DIR/install.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/install.log"
    die "cmake --install 失败"
}
mkdir -p "$STAGE/bin"
[ -d "$BUILD_DIR/bin" ] || die "构建目录缺少 bin/"
cp -a "$BUILD_DIR/bin/." "$STAGE/bin/"
for b in simple-ctx simple-backend; do
    [ -x "$STAGE/bin/$b" ] || die "staging 缺少示例可执行文件 bin/$b"
done
for f in include/ggml.h include/ggml-backend.h include/gguf.h lib/libggml.so lib/libggml-base.so; do
    [ -e "$STAGE/$f" ] || die "staging 缺少 $f"
done
cp -a LICENSE README.md "$STAGE/" 2>/dev/null || true
ls -lh "$STAGE/bin" | sed 's/^/  /'
ls -lh "$STAGE/lib" | sed 's/^/  /'
du -sh "$STAGE" | sed 's/^/  /'

echo "==== 6. 产物冒烟验证 ===="
for b in simple-ctx simple-backend; do
    ldd_out="$(ldd "$STAGE/bin/$b" 2>&1 || true)"
    if printf '%s\n' "$ldd_out" | grep -q 'not found'; then
        printf '%s\n' "$ldd_out"
        die "$b 存在缺失的动态库"
    fi
    printf '%s\n' "$ldd_out" | grep -q "libggml.*=> $STAGE/" \
        || { printf '%s\n' "$ldd_out"; die "$b 未通过包内 RPATH 解析到 $STAGE/lib/libggml"; }
done
echo "PASS: simple-ctx / simple-backend ldd 正常且解析到包内共享库"

for b in simple-ctx simple-backend; do
    out="$("$STAGE/bin/$b" 2>&1)" || die "$b 运行失败"
    printf '%s\n' "$out" | sed -n '1,12p' | sed 's/^/  /'
    printf '%s\n' "$out" | grep -q '60.00' || die "$b 矩阵乘法输出缺少 60.00"
    printf '%s\n' "$out" | grep -q '126.00' || die "$b 矩阵乘法输出缺少 126.00"
    echo "PASS: $b 运行正常"
done

# 验证 CMake package 可被下游 find_package 找到
grep -q 'ggml::ggml' "$STAGE/lib/cmake/ggml/ggml-config.cmake" \
    || die "ggml-config.cmake 缺少 ggml::ggml 目标"
echo "PASS: ggml CMake package 已安装"

echo "==== 7. 归档 ===="
cat >"$STAGE/VERSION.txt" <<EOF
project=ggml-org/ggml (ggml tensor library)
repo=${GGML_GIT_URL}
ref=${GGML_REF}
commit=${COMMIT}
version=${VER}
build_type=Release
generator=Ninja
compiler=$(gcc --version | sed -n '1p')
cmake=$(cmake --version | sed -n '1p')
native=OFF
tests=OFF
examples=ON
jobs=${GGML_JOBS}
build_seconds=${build_seconds}
smoke=ldd RPATH to package lib + simple-ctx/simple-backend matrix output
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

tar -czf "$ART_DIR/${PKG_NAME}.tar.gz" -C "$STAGE_PARENT" "$PKG_NAME"
printf '%s\n' "$VER" >"$ART_DIR/version.txt"
printf 'version=%s\nref=%s\ncommit=%s\n' "$VER" "$GGML_REF" "$COMMIT" >"$ART_DIR/revision.txt"
cp "$STAGE/VERSION.txt" "$ART_DIR/build-info.txt"
(
    cd "$ART_DIR"
    sha256sum -- "${PKG_NAME}.tar.gz" version.txt revision.txt build-info.txt >sha256sums.txt
)
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: ggml ${VER} 构建完成（commit=${COMMIT}）"
