#!/usr/bin/env bash
# TensorRT（NVIDIA/TensorRT）最新稳定版本 Linux x86_64 源码编译。
#
# 上游 TensorRT 仓库只包含 OSS 组件（插件、ONNX parser、samples、trtexec），
# 核心闭源库由官方 TensorRT GA 包提供。本脚本严格按 README 的 Linux 构建流程：
#   - 自动解析最新稳定 tag（vX.Y...，当前 v11.5），递归浅克隆源码与子模块；
#   - 安装 CUDA 12.9 toolkit（CUDA 12.9 GA 包）与 CMake >= 3.31；
#   - 下载官方 TensorRT Enterprise GA 包（Linux x86_64, cuda-12.9）并解压到工作目录；
#   - 以官方 GA 包为 CMAKE_PREFIX_PATH 配置并编译 OSS 组件：
#       libnvinfer_plugin.so（含 BERT/QKV 等 OSS 插件与 vc 插件）、
#       libnvonnxparser.so（含 protobuf/abseil/onnx 静态打包）、
#       samples 与 trtexec（BUILD_SAMPLES=ON）；
#     CUDA 架构按 TRT_CUDA_ARCHS（默认 89/Ada）裁剪，避免一次性编译全部 SM 巨量内核；
#   - 冒烟：校验生成的库/trtexec 均为 ELF、ldd 无缺失、SONAME 版本，
#     编译并运行 C++ smoke（链接自建库，校验 getInferLibVersion/
#     getNvOnnxParserVersion == 11.5.0 编码值 110500，并初始化插件库），
#     运行 trtexec --version；
#   - 打包自建库、头文件、trtexec/samples、许可证、文档、日志与 SHA256。
#
# 无 GPU 的 GitHub 托管 runner 上只做编译与 CPU 级加载/版本/初始化验证，
# 不执行 GPU 内核；产物需在 NVIDIA GPU 环境运行。
set -euo pipefail

TRT_GIT_URL="${TRT_GIT_URL:-https://github.com/NVIDIA/TensorRT.git}"
TRT_REF="${TRT_REF:-}"
TRT_CUDA_VERSION="${TRT_CUDA_VERSION:-12.9}"
TRT_CUDA_ARCHS="${TRT_CUDA_ARCHS:-89}"
JOBS="${JOBS:-$(nproc)}"

WORK_DIR="$PWD/_tensorrt_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TensorRT"
STAGE_DIR="$WORK_DIR/stage"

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
        tail -n 200 "$logf" >&2 || true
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

echo "==== 1. 解析最新稳定 tag 并递归克隆源码 ===="
if [ -z "$TRT_REF" ]; then
    TRT_REF="$(git ls-remote --tags --refs "$TRT_GIT_URL" 2>/dev/null \
        | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\(\.[0-9][0-9]*\)\?\)$#\1#p' \
        | sort -V | tail -n 1)"
    [ -n "$TRT_REF" ] || die "无法解析最新稳定 tag，可用 TRT_REF 显式指定"
fi
log "TRT_REF = $TRT_REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$TRT_REF" \
    --recurse-submodules --shallow-submodules "$TRT_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：$TRT_GIT_URL @ $TRT_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
TRT_VERSION="$(sed -n '1s/[[:space:]]//g;p' VERSION | tr -d '\r')"
printf '%s' "$TRT_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
    || die "VERSION 内容异常：$TRT_VERSION"
TAG_NUM="${TRT_REF#v}"
case "$TRT_VERSION" in
    "$TAG_NUM"|"$TAG_NUM".*) ;;
    *) die "VERSION ($TRT_VERSION) 与 tag ($TRT_REF) 不一致" ;;
esac
TRT_BASE="${TRT_VERSION%.*}"
for required in CMakeLists.txt VERSION LICENSE include/NvInfer.h include/NvInferVersion.h \
                plugin/CMakeLists.txt parsers/CMakeLists.txt parsers/onnx/CMakeLists.txt \
                samples/CMakeLists.txt; do
    [ -f "$required" ] || die "源码缺少 $required（子模块是否初始化？）"
done
log "commit=$COMMIT  VERSION=$TRT_VERSION  tag=$TRT_REF  cuda=$TRT_CUDA_VERSION  archs=$TRT_CUDA_ARCHS"
printf 'ref=%s\ncommit=%s\nversion=%s\n' "$TRT_REF" "$COMMIT" "$TRT_VERSION" >"$LOG_DIR/revision.txt"
printf '%s\n' "$TRT_VERSION" >"$LOG_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$LOG_DIR/commit.txt"

echo "==== 2. 安装基础工具、CMake >= 3.31 与 CUDA $TRT_CUDA_VERSION toolkit ===="
sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    ca-certificates curl wget git gnupg2 build-essential pkg-config file zstd xz-utils \
    unzip python3 python3-dev libssl-dev libcurl4-openssl-dev libgomp1
sudo apt-get clean

CMAKE_BIN="$(command -v cmake 2>/dev/null || true)"
CMAKE_VER=""
CMAKE_MAJOR=""
if [ -n "$CMAKE_BIN" ]; then
    CMAKE_VER="$("$CMAKE_BIN" --version 2>/dev/null | sed -n 's/^cmake version //p' | head -n 1)"
    CMAKE_MAJOR="${CMAKE_VER%%.*}"
fi
if [ -z "$CMAKE_VER" ] || [ "$(printf '%s\n%s\n' 3.31.0 "$CMAKE_VER" | sort -V | head -n 1)" != '3.31.0' ] \
    || [ "${CMAKE_MAJOR:-0}" -ge 4 ] 2>/dev/null; then
    log "系统 cmake 版本 '${CMAKE_VER:-none}' 不满足 3.31.x，下载官方 3.31.11 ..."
    curl -fsSL --retry 3 -o "$WORK_DIR/cmake-install.sh" \
        "https://github.com/Kitware/CMake/releases/download/v3.31.11/cmake-3.31.11-linux-x86_64.sh" \
        || die "下载 CMake 3.31.11 失败"
    chmod +x "$WORK_DIR/cmake-install.sh"
    "$WORK_DIR/cmake-install.sh" --prefix="$WORK_DIR/cmake" --exclude-subdir --skip-license \
        >"$LOG_DIR/cmake-install.log" 2>&1 || die "安装 CMake 3.31.11 失败"
    export PATH="$WORK_DIR/cmake/bin:$PATH"
    CMAKE_BIN="$WORK_DIR/cmake/bin/cmake"
    CMAKE_VER="$("$CMAKE_BIN" --version | sed -n 's/^cmake version //p' | head -n 1)"
fi
log "cmake=$CMAKE_VER  ($CMAKE_BIN)"

CUDA_PKG_TAG="${TRT_CUDA_VERSION//./-}"
CUDA_HOME="/usr/local/cuda-${TRT_CUDA_VERSION}"
if [ ! -x "$CUDA_HOME/bin/nvcc" ]; then
    keyring_deb="$WORK_DIR/cuda-keyring.deb"
    curl -fsSL --retry 3 -o "$keyring_deb" \
        "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb" \
        || die "下载 cuda-keyring 失败"
    sudo dpkg -i "$keyring_deb" >"$LOG_DIR/cuda-keyring.log" 2>&1
    sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
        "cuda-toolkit-${CUDA_PKG_TAG}" || die "安装 cuda-toolkit-${CUDA_PKG_TAG} 失败"
    sudo apt-get clean
fi
[ -x "$CUDA_HOME/bin/nvcc" ] || {
    ls -la /usr/local | sed -n '1,60p' || true
    die "未找到 $CUDA_HOME/bin/nvcc"
}
CUDA_INCLUDE_DIR="$(find "$CUDA_HOME" -type f -name 'cuda_runtime_api.h' -printf '%h\n' -quit 2>/dev/null || true)"
[ -n "$CUDA_INCLUDE_DIR" ] || die "未找到 cuda_runtime_api.h：$CUDA_HOME"
export CUDA_HOME
export CUDACXX="$CUDA_HOME/bin/nvcc"
export PATH="$CUDA_HOME/bin:$PATH"
export LD_LIBRARY_PATH="$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
nvcc --version | tail -n 2
g++ --version | sed -n '1p'
"$CMAKE_BIN" --version | sed -n '1p'
log "CUDA toolkit: $(nvcc --version | tail -n 1)"

echo "==== 3. 下载并解压 TensorRT Enterprise GA $TRT_VERSION 包 ===="
TRT_URL="https://developer.nvidia.com/downloads/compute/machine-learning/tensorrt/${TRT_BASE}/tars/TensorRT-Enterprise-${TRT_VERSION}-Linux-x86_64-cuda-${TRT_CUDA_VERSION}-Release-external.tar.zst"
TRT_ARCHIVE="$WORK_DIR/TensorRT-Enterprise-${TRT_VERSION}-cuda-${TRT_CUDA_VERSION}.tar.zst"
log "下载 $TRT_URL"
run_step trt-download curl -fL --retry 3 --retry-delay 5 -o "$TRT_ARCHIVE" "$TRT_URL"
ARCHIVE_BYTES="$(stat -c%s "$TRT_ARCHIVE")"
log "GA 包大小：$ARCHIVE_BYTES bytes"
[ "$ARCHIVE_BYTES" -gt 1000000000 ] || die "GA 包大小异常：$ARCHIVE_BYTES"
mkdir -p "$WORK_DIR/trt-ga"
run_step trt-extract tar --zstd -xf "$TRT_ARCHIVE" -C "$WORK_DIR/trt-ga"
rm -f "$TRT_ARCHIVE"
TRT_CONFIG="$(find "$WORK_DIR/trt-ga" -type f -name 'TensorRT-EnterpriseConfig.cmake' -print -quit)"
[ -n "$TRT_CONFIG" ] || {
    find "$WORK_DIR/trt-ga" -maxdepth 3 -type d | sed -n '1,80p' || true
    die "未找到 TensorRT-EnterpriseConfig.cmake"
}
TRT_ROOT="$(dirname "$TRT_CONFIG")"
while [ "$TRT_ROOT" != "/" ] \
    && ! { [ -f "$TRT_ROOT/include/NvInfer.h" ] && [ -e "$TRT_ROOT/lib/libnvinfer.so" ]; }; do
    TRT_ROOT="$(dirname "$TRT_ROOT")"
done
[ -f "$TRT_ROOT/include/NvInfer.h" ] || die "GA 包缺少 include/NvInfer.h（config=$TRT_CONFIG）"
[ -e "$TRT_ROOT/lib/libnvinfer.so" ] || {
    ls -la "$TRT_ROOT" "$TRT_ROOT/lib" 2>/dev/null | sed -n '1,80p' || true
    die "GA 包缺少 lib/libnvinfer.so：$TRT_ROOT"
}
log "TRT_ROOT=$TRT_ROOT (config=$TRT_CONFIG)"
find "$TRT_ROOT" -maxdepth 1 -mindepth 1 -printf '  %f\n' | sort | sed -n '1,40p'

echo "==== 4. CMake 配置 TensorRT OSS 组件 ===="
BUILD_DIR="$SRC_DIR/build"
OUT_DIR="$BUILD_DIR/out"
mkdir -p "$BUILD_DIR"
CMAKE_ARGS=(
    -S "$SRC_DIR" -B "$BUILD_DIR"
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_PREFIX_PATH="$TRT_ROOT"
    -DCUDAToolkit_ROOT="$CUDA_HOME"
    -DCMAKE_CUDA_ARCHITECTURES="$TRT_CUDA_ARCHS"
    -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$OUT_DIR"
    -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$OUT_DIR"
    -DCMAKE_ARCHIVE_OUTPUT_DIRECTORY="$OUT_DIR"
    -DBUILD_PLUGINS=ON
    -DBUILD_PARSERS=ON
    -DBUILD_SAMPLES=ON
    -DBUILD_PYTHON=OFF
    -DBUILD_SAFE_SAMPLES=OFF
    -DTRT_BUILD_ENABLE_MULTIDEVICE=OFF
    -DTRT_BUILD_TESTING=OFF
    -DTRT_BUILD_ALLOW_CCACHE=OFF
)
run_step configure "$CMAKE_BIN" "${CMAKE_ARGS[@]}"

echo "==== 5. 编译 TensorRT OSS（plugins + parsers + samples，-j$JOBS）===="
build_start="$(date -u +%s)"
run_step build "$CMAKE_BIN" --build "$BUILD_DIR" --parallel "$JOBS"
build_seconds=$(( $(date -u +%s) - build_start ))
log "编译完成，耗时 ${build_seconds}s"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

echo "==== 6. 校验自建库与 trtexec 产物 ===="
mapfile -t BUILT_LIBS < <(find "$OUT_DIR" -maxdepth 1 \( -name '*.so' -o -name '*.so.*' \) -printf '%f\n' | sort)
[ "${#BUILT_LIBS[@]}" -gt 0 ] || {
    ls -la "$OUT_DIR" "$BUILD_DIR" | sed -n '1,80p' || true
    die "输出目录未找到自建共享库：$OUT_DIR"
}
log "自建共享库：${BUILT_LIBS[*]}"
LIB_VER="${TRT_VERSION%.*}"
LIB_PLUGIN="$OUT_DIR/libnvinfer_plugin.so.$LIB_VER"
LIB_PARSER="$OUT_DIR/libnvonnxparser.so.$LIB_VER"
[ -f "$LIB_PLUGIN" ] || LIB_PLUGIN="$(find "$OUT_DIR" -maxdepth 1 -type f -name 'libnvinfer_plugin.so.*' | sort -V | tail -n 1)"
[ -f "$LIB_PARSER" ] || LIB_PARSER="$(find "$OUT_DIR" -maxdepth 1 -type f -name 'libnvonnxparser.so.*' | sort -V | tail -n 1)"
[ -f "$LIB_PLUGIN" ] || die "缺少 $OUT_DIR/libnvinfer_plugin.so.$LIB_VER"
[ -f "$LIB_PARSER" ] || die "缺少 $OUT_DIR/libnvonnxparser.so.$LIB_VER"
log "plugin=$LIB_PLUGIN  parser=$LIB_PARSER"
TRTEXEC="$(find "$OUT_DIR" "$BUILD_DIR" -maxdepth 3 -type f -name 'trtexec' -perm -u+x -print -quit 2>/dev/null || true)"
[ -n "$TRTEXEC" ] || {
    find "$OUT_DIR" "$BUILD_DIR" -maxdepth 3 -type f -perm -u+x | sed -n '1,80p' || true
    die "未找到 trtexec 可执行文件"
}
log "trtexec=$TRTEXEC"

# 无 GPU 的 runner 上 libnvinfer 依赖 libcuda.so.1；使用 CUDA toolkit 自带 stub 以便加载与版本查询。
STUB_DIR="$WORK_DIR/cuda_stub"
mkdir -p "$STUB_DIR"
CUDA_STUB="$(find "$CUDA_HOME" -type f -path '*/stubs/libcuda.so' -print -quit 2>/dev/null || true)"
if [ -n "$CUDA_STUB" ]; then
    ln -sf "$CUDA_STUB" "$STUB_DIR/libcuda.so.1"
    ln -sf "$CUDA_STUB" "$STUB_DIR/libcuda.so"
    log "使用 CUDA stub：$CUDA_STUB"
else
    log "警告：未找到 CUDA libcuda stub，ldd 可能报告 libcuda.so.1 缺失"
fi
export LD_LIBRARY_PATH="$STUB_DIR:$OUT_DIR:$TRT_ROOT/lib:$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

LDD_SUMMARY="$LOG_DIR/ldd-check.log"
: >"$LDD_SUMMARY"
check_elf_and_ldd() {
    local f="$1" label="$2" logf file_out soname
    logf="$LOG_DIR/ldd-${label}.log"
    file_out="$(file "$f")"
    printf '%s\n' "$file_out" >>"$LDD_SUMMARY"
    printf '%s\n' "$file_out" | grep -Eq 'ELF 64-bit|symbolic link' \
        || die "$label 不是 64 位 ELF：$file_out"
    ldd "$f" >"$logf" 2>&1 || true
    if grep -q 'not found' "$logf"; then
        cat "$logf" >&2
        die "$label 存在缺失动态库"
    fi
    soname="$(readelf -d "$f" 2>/dev/null | sed -n 's/.*SONAME.*\[\(.*\)\].*/\1/p' | head -n 1 || true)"
    printf 'rdynamic: %s  (%s)\n' "$f" "$soname" >>"$LDD_SUMMARY"
    sed -n '1,20p' "$logf" | sed 's/^/  /' || true
}
check_elf_and_ldd "$LIB_PLUGIN" libnvinfer_plugin
check_elf_and_ldd "$LIB_PARSER" libnvonnxparser
check_elf_and_ldd "$TRTEXEC" trtexec
for extra in "$OUT_DIR"/libnvinfer_vc_plugin.so*; do
    if [ -e "$extra" ] && [ ! -L "$extra" ]; then
        check_elf_and_ldd "$extra" libnvinfer_vc_plugin
    fi
done
readelf -d "$LIB_PLUGIN" >"$LOG_DIR/readelf-libnvinfer_plugin.log" 2>&1 || true
readelf -d "$LIB_PARSER" >"$LOG_DIR/readelf-libnvonnxparser.log" 2>&1 || true
grep -E 'SONAME|NEEDED' "$LOG_DIR/readelf-libnvinfer_plugin.log" | sed -n '1,20p' | sed 's/^/  /' || true
grep -E 'SONAME|NEEDED' "$LOG_DIR/readelf-libnvonnxparser.log" | sed -n '1,20p' | sed 's/^/  /' || true
log "PASS: 自建库与 trtexec ELF/ldd/SONAME 校验通过"

echo "==== 7. 冒烟测试（版本/插件初始化/trtexec --version）===="
cat >"$WORK_DIR/smoke.cpp" <<'EOF'
#include <cstdio>
#include <NvInferVersion.h>
#include <NvInferRuntime.h>
#include <NvOnnxParser.h>
#include <NvInferPlugin.h>

class SmokeLogger : public nvinfer1::ILogger {
public:
    void log(Severity severity, const char* msg) noexcept override {
        if (severity <= Severity::kWARNING) {
            std::fprintf(stderr, "[trt] %s\n", msg);
        }
    }
};

int main() {
    const int expected = static_cast<int>(NV_TENSORRT_MAJOR) * 10000
        + static_cast<int>(NV_TENSORRT_MINOR) * 100 + static_cast<int>(NV_TENSORRT_PATCH);
    const int libVersion = getInferLibVersion();
    const int parserVersion = getNvOnnxParserVersion();
    const int parserHeaderVersion = static_cast<int>(NV_ONNX_PARSER_VERSION);
    std::printf("header_version=%d.%d.%d.%d\n", NV_TENSORRT_MAJOR, NV_TENSORRT_MINOR,
        NV_TENSORRT_PATCH, NV_TENSORRT_BUILD);
    std::printf("expected_version_code=%d\n", expected);
    std::printf("infer_lib_version=%d\n", libVersion);
    std::printf("onnx_parser_version=%d\n", parserVersion);
    std::printf("onnx_parser_header_version=%d\n", parserHeaderVersion);
    if (libVersion != expected || parserVersion != parserHeaderVersion || parserVersion <= 0) {
        return 1;
    }
    SmokeLogger logger;
    const bool pluginsInitialized = initLibNvInferPlugins(&logger, "");
    std::printf("plugins_initialized=%d\n", pluginsInitialized ? 1 : 0);
    return pluginsInitialized ? 0 : 2;
}
EOF
run_step smoke-compile g++ -std=c++17 "$WORK_DIR/smoke.cpp" \
    -I"$CUDA_INCLUDE_DIR" -I"$SRC_DIR/include" -I"$TRT_ROOT/include" \
    -L"$OUT_DIR" -L"$TRT_ROOT/lib" -L"$CUDA_HOME/lib64" \
    -Wl,-rpath,"$OUT_DIR" -Wl,-rpath,"$TRT_ROOT/lib" -Wl,-rpath,"$CUDA_HOME/lib64" \
    -Wl,-rpath-link,"$OUT_DIR:$TRT_ROOT/lib:$CUDA_HOME/lib64:$STUB_DIR" \
    -lnvonnxparser -lnvinfer_plugin -lnvinfer -ldl -lpthread -lrt \
    -o "$WORK_DIR/smoke"
run_step smoke-run timeout 60 "$WORK_DIR/smoke"
cat "$LOG_DIR/smoke-run.log" | sed 's/^/  /'
grep -Eq '^infer_lib_version=110500$' "$LOG_DIR/smoke-run.log" \
    || die "getInferLibVersion 非预期：$(grep '^infer_lib_version=' "$LOG_DIR/smoke-run.log" || true)"
PARSER_VERSION="$(sed -n 's/^onnx_parser_version=//p' "$LOG_DIR/smoke-run.log" | head -n 1)"
PARSER_HEADER_VERSION="$(sed -n 's/^onnx_parser_header_version=//p' "$LOG_DIR/smoke-run.log" | head -n 1)"
[ -n "$PARSER_VERSION" ] && [ "$PARSER_VERSION" = "$PARSER_HEADER_VERSION" ] && [ "$PARSER_VERSION" -gt 0 ] \
    || die "getNvOnnxParserVersion 与头文件 NV_ONNX_PARSER_VERSION 不一致：lib=${PARSER_VERSION:-none} header=${PARSER_HEADER_VERSION:-none}"
grep -Eq '^plugins_initialized=1$' "$LOG_DIR/smoke-run.log" \
    || die "initLibNvInferPlugins 初始化失败"
log "PASS: 自建 libnvonnxparser/libnvinfer_plugin 版本与插件初始化通过"

run_step trtexec-version timeout 60 "$TRTEXEC" --version
cat "$LOG_DIR/trtexec-version.log" | sed 's/^/  /'
grep -Eq '11\.5\.0|110500|TensorRT' "$LOG_DIR/trtexec-version.log" \
    || die "trtexec --version 输出未包含预期 TensorRT 版本信息"
log "PASS: trtexec --version 通过"

echo "==== 8. 打包产物 ===="
PKG_NAME="tensorrt-oss-${TRT_VERSION}-linux-x86_64-cuda${TRT_CUDA_VERSION}-sm${TRT_CUDA_ARCHS}"
PKG_ROOT="$STAGE_DIR/$PKG_NAME"
rm -rf "$STAGE_DIR"
mkdir -p "$PKG_ROOT/bin" "$PKG_ROOT/lib" "$PKG_ROOT/include" "$PKG_ROOT/share/doc/tensorrt"
cp -a "$SRC_DIR/include/." "$PKG_ROOT/include/"
for lib in "$OUT_DIR"/lib*.so*; do
    [ -e "$lib" ] || continue
    cp -a "$lib" "$PKG_ROOT/lib/"
done
for exe in "$OUT_DIR"/trtexec "$OUT_DIR"/sample_* "$OUT_DIR"/getSupportedAPITest; do
    [ -f "$exe" ] && [ -x "$exe" ] || continue
    cp -a "$exe" "$PKG_ROOT/bin/"
done
[ -x "$PKG_ROOT/bin/trtexec" ] || cp -a "$TRTEXEC" "$PKG_ROOT/bin/trtexec"
cp "$SRC_DIR/LICENSE" "$SRC_DIR/NOTICE" "$PKG_ROOT/share/doc/tensorrt/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/share/doc/tensorrt/"
cp "$SRC_DIR/CHANGELOG.md" "$PKG_ROOT/share/doc/tensorrt/" 2>/dev/null || true
cp "$LOG_DIR/version.txt" "$PKG_ROOT/VERSION"
cat >"$PKG_ROOT/BUILD_INFO.txt" <<EOF
project=NVIDIA/TensorRT (TensorRT OSS components)
repo=${TRT_GIT_URL}
ref=${TRT_REF}
commit=${COMMIT}
version=${TRT_VERSION}
ga_package=TensorRT-Enterprise-${TRT_VERSION}-Linux-x86_64-cuda-${TRT_CUDA_VERSION}-Release-external.tar.zst
ga_package_url=${TRT_URL}
cuda_toolkit=${TRT_CUDA_VERSION} ($(nvcc --version | tail -n 1))
cmake=${CMAKE_VER}
compiler=$(g++ --version | sed -n '1p')
build_type=Release
cuda_architectures=${TRT_CUDA_ARCHS}
components=BUILD_PLUGINS=ON (nvinfer_plugin + BERT/QKV plugins + vc plugin), BUILD_PARSERS=ON (nvonnxparser), BUILD_SAMPLES=ON (trtexec + samples), BUILD_PYTHON=OFF
built_libraries=$(printf '%s ' "${BUILT_LIBS[@]}")
build_seconds=${build_seconds}
smoke=C++ smoke linked against built libs: getInferLibVersion==110500 + getNvOnnxParserVersion==NV_ONNX_PARSER_VERSION + initLibNvInferPlugins + trtexec --version; ELF/ldd/SONAME checked
scope=OSS source build against official TensorRT GA runtime libraries; no GPU kernels executed on GPU-less runner
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
TAR_NAME="${PKG_NAME}.tar.gz"
tar -C "$STAGE_DIR" -czf "$ART_DIR/$TAR_NAME" "$PKG_NAME"

cp "$LOG_DIR/version.txt" "$ART_DIR/version.txt"
cp "$LOG_DIR/commit.txt" "$ART_DIR/commit.txt"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
cp "$LOG_DIR/ldd-check.log" "$ART_DIR/ldd-check.txt"
cp "$LOG_DIR/smoke-run.log" "$ART_DIR/smoke.log"
cp "$LOG_DIR/trtexec-version.log" "$ART_DIR/trtexec-version.log"
cp "$LOG_DIR/readelf-libnvinfer_plugin.log" "$ART_DIR/readelf-libnvinfer_plugin.txt"
cp "$LOG_DIR/readelf-libnvonnxparser.log" "$ART_DIR/readelf-libnvonnxparser.txt"
cp "$PKG_ROOT/BUILD_INFO.txt" "$ART_DIR/BUILD_INFO.txt"
(
    cd "$ART_DIR"
    sha256sum ./* >SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: TensorRT OSS ${TRT_VERSION} (CUDA ${TRT_CUDA_VERSION}, sm${TRT_CUDA_ARCHS}) 源码编译与打包完成（commit=${COMMIT}）"
