#!/usr/bin/env bash
# CUDA-TransFusion（wep21/CUDA-TransFusion）Linux x86_64 源码编译。
#
# 上游是 TransFusion（CVPR 2022）的 C++/CUDA/TensorRT 推理实现：
#   - 共享库 libtransfusion.so：CUDA 预处理内核（voxelization/pillar 生成、
#     点云过滤）+ TensorRT engine 加载与推理封装（src/kernels.cu、
#     src/preprocess.cpp、src/transfusion.cpp）；
#   - 可执行文件 transfusion_main：读取 nuScenes 风格 .pcd.bin 点云，调用
#     libtransfusion.so 推理并用 Open3D 可视化检测框（src/main.cpp）。
# 环境严格按上游 README：Ubuntu 22.04 + CUDA 12.1 + cuDNN 8.9.2.26-1+cuda12.1
# + TensorRT 8.6.1.6-1+cuda12.0 + CMake >= 3.18（系统 3.22）+ Ninja：
#   - 通过 NVIDIA CUDA apt 源安装最小 CUDA 12.1 工具链（cuda-nvcc-12-1 +
#     cudart + libcublas 运行时）与 cuDNN 8.9.2.26 运行时；
#   - 通过 NVIDIA CUDA apt 源安装 TensorRT 8.6.1.6 运行时库
#     （libnvinfer8 / libnvinfer-plugin8 / libnvonnxparsers8），并从
#     libnvinfer-headers-dev、libnvonnxparsers-dev deb 提取 TensorRT 头文件，
#     在本地 toolchain 前缀中提供 FindTensorRT.cmake 所需的 include/ 与 lib/
#     （libnvinfer.so 等符号链接，避免安装 2GB+ 的 TensorRT 完整 tar 包与
#     libnvinfer-dev / libcudnn8-dev 开发包）；
#   - Open3D：README 的 apt libopen3d-dev 在 jammy 为 0.14.1，而上游 CMake
#     未找到系统包时会 FetchContent 编译 Open3D v0.17.0（耗时过长）。本脚本
#     使用 Open3D 官方 v0.17.0 cxx11-abi devel 预编译包（与 FetchContent tag
#     一致），固定 SHA256，安装其运行时依赖 libc++1/libgl1 并传入
#     -DOpen3D_DIR，禁止触发 FetchContent；
#   - 源码为上游默认分支最新提交（可用 TRANSFUSION_CUDA_REF 覆盖），浅克隆；
#   - `cmake -G Ninja -DCMAKE_BUILD_TYPE=Release` + `cmake --build` +
#     `cmake --install`，CUDA 架构按 CMakeLists.txt 编译 sm_75/80/86；
#   - 校验产物 ELF 64-bit / SONAME / NEEDED / ldd 无缺失、libtransfusion.so
#     导出 transfusion 命名空间符号；
#   - 冒烟（无 GPU runner）：(1) 编译并运行 C++ 程序链接 libtransfusion.so
#     与 TensorRT，校验 getInferLibVersion() == 头文件 NV_TENSORRT_VERSION
#     且 8.6.1，getNvOnnxParserVersion() == NV_ONNX_PARSER_VERSION；
#     (2) 以不存在的 .pcd.bin 运行 transfusion_main，验证可执行文件加载
#     libtransfusion.so / Open3D 并走读文件失败路径（GPU 推理、TensorRT
#     .plan 构建与 Open3D 窗口在无 GPU runner 上不执行，产物需 NVIDIA GPU
#     环境配合 .plan 使用）。
#   - 打包 libtransfusion.so、transfusion_main、transfusion 头文件、文档、
#     BUILD_INFO、日志与 SHA256。
set -euo pipefail

REPO_URL="https://github.com/wep21/CUDA-TransFusion.git"
WORK_DIR="$PWD/_transfusion_cuda_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
BUILD_DIR="$WORK_DIR/build"
STAGE_DIR="$WORK_DIR/stage"
JOBS="${TRANSFUSION_CUDA_JOBS:-4}"

TRT_VERSION="8.6.1.6"
TRT_PKG_VERSION="${TRT_VERSION}-1+cuda12.0"
CUDNN_PKG_VERSION="8.9.2.26-1+cuda12.1"
CUDA_VERSION="12.1"
CUDA_HOME="/usr/local/cuda-${CUDA_VERSION}"
NV_REPO="https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64"

OPEN3D_VERSION="0.17.0"
OPEN3D_TARBALL="open3d-devel-linux-x86_64-cxx11-abi-${OPEN3D_VERSION}.tar.xz"
OPEN3D_URL="https://github.com/isl-org/Open3D/releases/download/v${OPEN3D_VERSION}/${OPEN3D_TARBALL}"
OPEN3D_SHA256="191944b1edb0f83204bd5e4f948a469b1906c1f6cddfc61b9c8cc25a1ef63197"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run_step() {
    local name="$1"
    shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name} ..."
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
        tail -n 250 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "完成 ${name}（$((end - start))s）"
    tail -n 8 "$logf" | sed 's/^/  /' || true
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 安装基础构建工具、NVIDIA 源与 GPU 运行时依赖 ===="
run_step apt-base sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
run_step apt-base-install sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    ca-certificates curl wget git gnupg2 build-essential ninja-build cmake xz-utils \
    file binutils pkg-config libc++1 libgl1 libgl1-mesa-dev libglu1-mesa-dev \
    libx11-6 libudev1 libgomp1
sudo apt-get clean

keyring_deb="$WORK_DIR/cuda-keyring.deb"
run_step nv-repo-keyring curl -fsSL --retry 3 -o "$keyring_deb" \
    "${NV_REPO}/cuda-keyring_1.1-1_all.deb"
run_step nv-repo-keyring-install sudo dpkg -i "$keyring_deb"
run_step apt-nv-update sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
run_step apt-gpu-runtime sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    "cuda-nvcc-${CUDA_VERSION//./-}" \
    "cuda-cudart-${CUDA_VERSION//./-}" \
    "cuda-cudart-dev-${CUDA_VERSION//./-}" \
    "libcublas-${CUDA_VERSION//./-}" \
    "libcudnn8=${CUDNN_PKG_VERSION}" \
    "libnvinfer8=${TRT_PKG_VERSION}" \
    "libnvinfer-plugin8=${TRT_PKG_VERSION}" \
    "libnvonnxparsers8=${TRT_PKG_VERSION}"
sudo apt-get clean

[ -x "$CUDA_HOME/bin/nvcc" ] || {
    ls -la /usr/local | sed -n '1,60p' || true
    die "未找到 $CUDA_HOME/bin/nvcc"
}
[ -f "$CUDA_HOME/include/cuda_runtime.h" ] || die "缺少 CUDA 头文件 $CUDA_HOME/include/cuda_runtime.h"
[ -e "$CUDA_HOME/lib64/libcudart.so" ] || die "缺少 $CUDA_HOME/lib64/libcudart.so"
for lib in libcudnn.so.8 libcublas.so.12 libcublasLt.so.12 \
           libnvinfer.so.8 libnvinfer_plugin.so.8 libnvonnxparser.so.8; do
    found=0
    for dir in /usr/lib/x86_64-linux-gnu "$CUDA_HOME/lib64" "$CUDA_HOME/targets/x86_64-linux/lib"; do
        if [ -e "${dir}/${lib}" ]; then
            found=1
            break
        fi
    done
    if [ "$found" -ne 1 ] && ldconfig -p 2>/dev/null | grep -q "[[:space:]]${lib}[[:space:]]"; then
        found=1
    fi
    [ "$found" -eq 1 ] || die "缺少运行时库 ${lib}（已检查 /usr/lib/x86_64-linux-gnu、${CUDA_HOME}/lib64 与 ldconfig）"
done
export CUDA_HOME CUDA_PATH="$CUDA_HOME" CUDACXX="$CUDA_HOME/bin/nvcc"
export PATH="$CUDA_HOME/bin:$PATH"
nvcc --version | tail -n 3
cmake --version | sed -n '1p'
ninja --version
g++ --version | sed -n '1p'

echo "==== 2. 准备 TensorRT ${TRT_VERSION} 头文件与本地 toolchain 前缀 ===="
TRT_TOOL_DIR="$WORK_DIR/tensorrt"
mkdir -p "$TRT_TOOL_DIR/include" "$TRT_TOOL_DIR/lib" "$WORK_DIR/trt-extract"
for deb in \
    "libnvinfer-headers-dev_${TRT_PKG_VERSION}_amd64.deb" \
    "libnvonnxparsers-dev_${TRT_PKG_VERSION}_amd64.deb"; do
    run_step "trt-header-download-${deb%%_*}" curl -fsSL --retry 3 \
        -o "$WORK_DIR/$deb" "${NV_REPO}/${deb}"
    run_step "trt-header-extract-${deb%%_*}" dpkg-deb -x "$WORK_DIR/$deb" "$WORK_DIR/trt-extract"
done
cp "$WORK_DIR/trt-extract/usr/include/x86_64-linux-gnu/"*.h "$TRT_TOOL_DIR/include/"
for hdr in NvInfer.h NvInferRuntime.h NvInferVersion.h NvOnnxConfig.h NvOnnxParser.h; do
    [ -f "$TRT_TOOL_DIR/include/$hdr" ] || die "缺少 TensorRT 头文件 $hdr"
done
ln -sf /usr/lib/x86_64-linux-gnu/libnvinfer.so.8 "$TRT_TOOL_DIR/lib/libnvinfer.so"
ln -sf /usr/lib/x86_64-linux-gnu/libnvinfer_plugin.so.8 "$TRT_TOOL_DIR/lib/libnvinfer_plugin.so"
ln -sf /usr/lib/x86_64-linux-gnu/libnvonnxparser.so.8 "$TRT_TOOL_DIR/lib/libnvonnxparser.so"
[ -e "$TRT_TOOL_DIR/lib/libnvinfer.so" ] || die "TensorRT toolchain 前缀中 libnvinfer.so 不可用"
log "TRT_TOOL_DIR=$TRT_TOOL_DIR ($(ls "$TRT_TOOL_DIR/lib" | tr '\n' ' '))"

echo "==== 3. 下载并校验 Open3D ${OPEN3D_VERSION} 预编译 devel 包 ===="
run_step open3d-download curl -fsSL --retry 3 -o "$WORK_DIR/$OPEN3D_TARBALL" "$OPEN3D_URL"
echo "${OPEN3D_SHA256}  $WORK_DIR/$OPEN3D_TARBALL" | sha256sum -c - \
    || die "Open3D 预编译包 SHA256 校验失败"
run_step open3d-extract tar -xJf "$WORK_DIR/$OPEN3D_TARBALL" -C "$WORK_DIR"
OPEN3D_DIR="$WORK_DIR/open3d-devel-linux-x86_64-cxx11-abi-${OPEN3D_VERSION}"
[ -f "$OPEN3D_DIR/lib/cmake/Open3D/Open3DConfig.cmake" ] || die "Open3DConfig.cmake 缺失"
[ -f "$OPEN3D_DIR/lib/libOpen3D.so" ] || die "libOpen3D.so 缺失"
[ -f "$OPEN3D_DIR/include/open3d/Open3D.h" ] || die "Open3D 头文件缺失"
rm -f "$WORK_DIR/$OPEN3D_TARBALL"
log "OPEN3D_DIR=$OPEN3D_DIR"

echo "==== 4. 解析并克隆 CUDA-TransFusion 默认分支最新提交 ===="
if [ -n "${TRANSFUSION_CUDA_REF:-}" ]; then
    git -c core.autocrlf=false clone --quiet --depth=1 --branch "$TRANSFUSION_CUDA_REF" "$REPO_URL" "$SRC_DIR" \
        || die "git clone 失败：$REPO_URL @ $TRANSFUSION_CUDA_REF"
else
    git -c core.autocrlf=false clone --quiet --depth=1 "$REPO_URL" "$SRC_DIR" \
        || die "git clone 失败：$REPO_URL"
fi
cd "$SRC_DIR"
REF="$(git rev-parse --abbrev-ref HEAD)"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="${COMMIT:0:12}"
VERSION="commit-${SHORT_COMMIT}"
for required in CMakeLists.txt cmake/FindTensorRT.cmake src/main.cpp src/transfusion.cpp \
                src/preprocess.cpp src/kernels.cu include/transfusion/transfusion.hpp \
                include/transfusion/preprocess.hpp include/transfusion/kernels.hpp \
                include/transfusion/parameters.hpp README.md; do
    [ -f "$required" ] || die "源码缺少 $required"
done
log "ref=$REF commit=$COMMIT version=$VERSION"
printf 'ref=%s\ncommit=%s\nshort_commit=%s\nversion=%s\n' "$REF" "$COMMIT" "$SHORT_COMMIT" "$VERSION" >"$LOG_DIR/revision.txt"
printf '%s\n' "$VERSION" >"$LOG_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$LOG_DIR/commit.txt"

echo "==== 5. CMake 配置、编译并安装 CUDA-TransFusion ===="
run_step configure cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CUDA_COMPILER="$CUDA_HOME/bin/nvcc" \
    -DCUDAToolkit_ROOT="$CUDA_HOME" \
    -DOpen3D_DIR="$OPEN3D_DIR/lib/cmake/Open3D" \
    -DTensorRT_DIR="$TRT_TOOL_DIR"
grep -q "^Open3D_DIR:[^=]*=.*open3d-devel-linux-x86_64-cxx11-abi-${OPEN3D_VERSION}/lib/cmake/Open3D$" \
    "$BUILD_DIR/CMakeCache.txt" || die "CMake 未命中本地 Open3DConfig.cmake"
grep -q "^TensorRT_INCLUDE_DIR:[^=]*=.*/tensorrt/include$" "$BUILD_DIR/CMakeCache.txt" \
    || die "FindTensorRT 未命中本地 TensorRT 头文件"
grep -q "^TensorRT_LIBRARY:[^=]*=.*/tensorrt/lib/libnvinfer.so$" "$BUILD_DIR/CMakeCache.txt" \
    || die "FindTensorRT 未命中本地 libnvinfer.so"
[ ! -d "$BUILD_DIR/_deps/open3d-src" ] || die "Open3D 未命中预编译包，触发了 FetchContent"
grep -E '^(Open3D_DIR|TensorRT_INCLUDE_DIR|TensorRT_LIBRARY|TensorRT_VERSION_STRING):' \
    "$BUILD_DIR/CMakeCache.txt" | sed 's/^/  /'

run_step build cmake --build "$BUILD_DIR" -j "$JOBS"
run_step install cmake --install "$BUILD_DIR" --prefix "$STAGE_DIR"

echo "==== 6. 校验产物（ELF/SONAME/NEEDED/ldd/导出符号）===="
LIB_SO="$STAGE_DIR/lib/libtransfusion.so"
MAIN_BIN="$STAGE_DIR/bin/transfusion_main"
[ -f "$LIB_SO" ] || die "未生成 $LIB_SO"
[ -x "$MAIN_BIN" ] || die "未生成可执行文件 $MAIN_BIN"
export LD_LIBRARY_PATH="$STAGE_DIR/lib:$OPEN3D_DIR/lib:$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

file "$LIB_SO" | grep -Eq 'ELF 64-bit.*shared object' || { file "$LIB_SO"; die "libtransfusion.so 非 64 位 ELF 共享库"; }
file "$MAIN_BIN" | grep -Eq 'ELF 64-bit.*executable' || { file "$MAIN_BIN"; die "transfusion_main 非 64 位 ELF 可执行文件"; }
readelf -d "$LIB_SO" | grep -q 'SONAME.*\[libtransfusion\.so\]' || die "libtransfusion.so 缺少 SONAME"
for needed in libnvinfer.so.8 libcudart.so.12; do
    readelf -d "$LIB_SO" | grep -q "NEEDED.*\[${needed}\]" || { readelf -d "$LIB_SO"; die "libtransfusion.so 未链接 ${needed}"; }
done
readelf -d "$MAIN_BIN" | grep -q 'NEEDED.*\[libtransfusion\.so\]' || { readelf -d "$MAIN_BIN"; die "transfusion_main 未链接 libtransfusion.so"; }
readelf -d "$MAIN_BIN" | grep -q 'NEEDED.*\[libOpen3D\.so\]' || { readelf -d "$MAIN_BIN"; die "transfusion_main 未链接 libOpen3D.so"; }
nm -D --defined-only "$LIB_SO" | grep -q '_ZN11transfusion' \
    || { nm -D --defined-only "$LIB_SO" | tail -n 40 >&2 || true; die "libtransfusion.so 未导出 transfusion 命名空间符号"; }

LDD_SUMMARY="$LOG_DIR/ldd-check.log"
: >"$LDD_SUMMARY"
for bin in "$LIB_SO" "$MAIN_BIN"; do
    base="$(basename "$bin")"
    file_out="$(file "$bin")"
    ldf="$LOG_DIR/ldd-${base}.log"
    ldd "$bin" >"$ldf" 2>&1 || true
    if grep -q 'not found' "$ldf"; then
        cat "$ldf" >&2
        die "$base 存在缺失动态库"
    fi
    {
        echo "== $bin"
        printf '%s\n' "$file_out"
        grep -E 'SONAME|NEEDED|RPATH|RUNPATH' <(readelf -d "$bin" 2>/dev/null || true)
        printf '%s\n' "$(ldd "$bin" 2>&1 || true)"
        echo "resolved_libs=$(grep -c '=>' "$ldf")"
    } >>"$LDD_SUMMARY"
    log "  ok: $(basename "$bin") ($(stat -c%s "$bin") bytes, $(grep -c '=>' "$ldf") resolved libs)"
done
log "PASS: 产物 ELF/SONAME/NEEDED/ldd/导出符号校验通过"

echo "==== 7. 冒烟测试（TensorRT/ONNX parser 版本校验 + CLI 读取失败路径）===="
cat >"$WORK_DIR/smoke.cpp" <<'CPPEOF'
#include "transfusion/transfusion.hpp"
#include "transfusion/parameters.hpp"

#include <NvInfer.h>
#include <NvInferRuntime.h>
#include <NvOnnxParser.h>

#include <cstdint>
#include <cstdio>

int main() {
    const int32_t infer_lib = getInferLibVersion();
    const int32_t onnx_lib = getNvOnnxParserVersion();
    const int32_t header_code = static_cast<int32_t>(NV_TENSORRT_VERSION);
    const int32_t onnx_header = static_cast<int32_t>(NV_ONNX_PARSER_VERSION);
    std::printf("header_version=%d.%d.%d\n", NV_TENSORRT_MAJOR, NV_TENSORRT_MINOR, NV_TENSORRT_PATCH);
    std::printf("header_version_code=%d\n", header_code);
    std::printf("infer_lib_version=%d\n", infer_lib);
    std::printf("onnx_parser_header_version=%d\n", onnx_header);
    std::printf("onnx_parser_lib_version=%d\n", onnx_lib);
    int rc = 0;
    if (infer_lib != header_code) {
        std::fprintf(stderr, "TensorRT infer lib version mismatch: lib=%d header=%d\n", infer_lib, header_code);
        rc = 2;
    }
    if (onnx_lib != onnx_header) {
        std::fprintf(stderr, "TensorRT ONNX parser version mismatch: lib=%d header=%d\n", onnx_lib, onnx_header);
        rc = 3;
    }
    return rc;
}
CPPEOF
run_step smoke-build c++ -std=c++17 -O2 \
    -I"$SRC_DIR/include" -I"$TRT_TOOL_DIR/include" -I"$CUDA_HOME/include" \
    "$WORK_DIR/smoke.cpp" \
    -Wl,--no-as-needed -L"$STAGE_DIR/lib" -ltransfusion -Wl,--as-needed \
    -L"$TRT_TOOL_DIR/lib" -L"$CUDA_HOME/lib64" \
    -lnvinfer -lnvonnxparser \
    -o "$WORK_DIR/smoke"
run_step smoke-run env LD_LIBRARY_PATH="$STAGE_DIR/lib:$OPEN3D_DIR/lib:$CUDA_HOME/lib64" "$WORK_DIR/smoke"
cat "$LOG_DIR/smoke-run.log" | sed 's/^/  /'
grep -q '^header_version=8\.6\.1$' "$LOG_DIR/smoke-run.log" || die "TensorRT 头文件版本不是 8.6.1"
grep -q '^infer_lib_version=' "$LOG_DIR/smoke-run.log" || die "冒烟未输出 infer_lib_version"
grep -q '^onnx_parser_lib_version=' "$LOG_DIR/smoke-run.log" || die "冒烟未输出 onnx_parser_lib_version"
cp "$LOG_DIR/smoke-run.log" "$LOG_DIR/smoke.log"

# 运行 transfusion_main 走“输入点云不存在”的早期失败路径：
# 该路径在 cudaStreamCreate / TensorRT engine 加载 / Open3D 窗口之前返回，
# 可验证可执行文件能加载 libtransfusion.so 与 libOpen3D.so。
set +e
LD_LIBRARY_PATH="$STAGE_DIR/lib:$OPEN3D_DIR/lib:$CUDA_HOME/lib64" \
    "$MAIN_BIN" "$WORK_DIR/does_not_exist.pcd.bin" "$WORK_DIR/does_not_exist.plan" \
    >"$LOG_DIR/main-missing-input.log" 2>&1
main_rc=$?
set -e
{
    echo "exit_code=${main_rc}"
    cat "$LOG_DIR/main-missing-input.log"
} >"$LOG_DIR/cli-smoke.log"
cat "$LOG_DIR/cli-smoke.log" | sed 's/^/  /'
[ "$main_rc" -ne 0 ] || die "transfusion_main 对不存在输入不应返回 0"
if grep -q 'error while loading shared libraries' "$LOG_DIR/cli-smoke.log"; then
    die "transfusion_main 动态库加载失败"
fi
grep -q 'Failed to read' "$LOG_DIR/cli-smoke.log" || die "transfusion_main 缺少读取失败提示"
log "PASS: TensorRT/ONNX parser 版本冒烟与 CLI 失败路径冒烟通过（无 GPU，未执行 CUDA 内核/TensorRT 推理）"

echo "==== 8. 打包产物 ===="
PKG_NAME="transfusion-cuda-${SHORT_COMMIT}-linux-x86_64-cu121-trt861-sm75-80-86"
PKG_ROOT="$STAGE_DIR/pkg/$PKG_NAME"
rm -rf "$STAGE_DIR/pkg"
mkdir -p "$PKG_ROOT/lib" "$PKG_ROOT/bin" "$PKG_ROOT/include" "$PKG_ROOT/share/doc/transfusion-cuda"
cp -a "$LIB_SO" "$PKG_ROOT/lib/"
cp -a "$MAIN_BIN" "$PKG_ROOT/bin/"
cp -a "$SRC_DIR/include/transfusion" "$PKG_ROOT/include/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/share/doc/transfusion-cuda/README.md"
cp "$LOG_DIR/version.txt" "$PKG_ROOT/VERSION"
cat >"$PKG_ROOT/BUILD_INFO.txt" <<EOF
project=wep21/CUDA-TransFusion (TransFusion inference with CUDA/TensorRT, C++/CUDA)
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
version=${VERSION}
cuda_toolkit=nvcc 12.1 ($(nvcc --version | tail -n 1 | sed 's/^[[:space:]]*//'))
cudnn_package=libcudnn8 ${CUDNN_PKG_VERSION}
tensorrt_package=libnvinfer8/libnvinfer-plugin8/libnvonnxparsers8 ${TRT_PKG_VERSION} (headers from libnvinfer-headers-dev + libnvonnxparsers-dev)
open3d=Open3D ${OPEN3D_VERSION} prebuilt devel linux-x86_64 cxx11-abi (sha256 ${OPEN3D_SHA256})
cuda_archs=75;80;86 (from upstream CMakeLists.txt)
compiler=$(g++ --version | sed -n '1p')
cmake=$(cmake --version | sed -n '1p')
build_type=Release
configure_command=cmake -S <src> -B <build> -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_CUDA_COMPILER=${CUDA_HOME}/bin/nvcc -DCUDAToolkit_ROOT=${CUDA_HOME} -DOpen3D_DIR=<open3d>/lib/cmake/Open3D -DTensorRT_DIR=<tensorrt-prefix>
build_command=cmake --build <build> -j ${JOBS}; cmake --install <build> --prefix <stage>
artifacts=lib/libtransfusion.so, bin/transfusion_main, include/transfusion/*.hpp
smoke=linked C++ smoke checks getInferLibVersion()==NV_TENSORRT_VERSION and getNvOnnxParserVersion()==NV_ONNX_PARSER_VERSION; transfusion_main run with nonexistent .pcd.bin verifies early read-failure path; no GPU kernel or TensorRT engine execution on runner
runtime_notes=requires NVIDIA GPU + TensorRT 8.6 runtime + Open3D 0.17 runtime (libc++1/libgl1) to load .plan and render; sample/transfusion.onnx not included in package
license_note=upstream repository has no top-level LICENSE file; source files carry SPDX Apache-2.0 headers (Copyright NVIDIA CORPORATION & AFFILIATES)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
TAR_NAME="${PKG_NAME}.tar.gz"
tar -C "$STAGE_DIR/pkg" -czf "$ART_DIR/$TAR_NAME" "$PKG_NAME"

cp "$LOG_DIR/version.txt" "$ART_DIR/version.txt"
cp "$LOG_DIR/commit.txt" "$ART_DIR/commit.txt"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
cp "$LOG_DIR/smoke.log" "$ART_DIR/smoke.log"
cp "$LOG_DIR/cli-smoke.log" "$ART_DIR/cli-smoke.log"
cp "$LDD_SUMMARY" "$ART_DIR/ldd-check.txt"
cp "$PKG_ROOT/BUILD_INFO.txt" "$ART_DIR/BUILD_INFO.txt"
tail -n 500 "$LOG_DIR/build.log" >"$ART_DIR/build-tail.log" 2>/dev/null || true

tar -tzf "$ART_DIR/$TAR_NAME" >"$LOG_DIR/tar-list.txt"
for f in lib/libtransfusion.so bin/transfusion_main include/transfusion/transfusion.hpp; do
    grep -q "/${f}$" "$LOG_DIR/tar-list.txt" || die "打包产物缺少 $f"
done
log "tarball: $TAR_NAME ($(stat -c%s "$ART_DIR/$TAR_NAME") bytes, $(wc -l < "$LOG_DIR/tar-list.txt") entries)"
(
    cd "$ART_DIR"
    find . -maxdepth 1 -type f ! -name SHA256SUMS.txt -printf '%f\n' | sort | xargs sha256sum >SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: CUDA-TransFusion ${VERSION} 源码编译与打包完成（commit=${COMMIT}）"
