#!/usr/bin/env bash
#
# LMDeploy（InternLM/lmdeploy）TurboMind C++/CUDA 推理引擎 Linux x86_64 源码编译。
# 只构建 Python 扩展 _turbomind 及其依赖（NCCL 多卡 stub、gloo、xgrammar、cutlass 等），
# 不构建整个 lmdeploy wheel / python 包；产物仅包含 lmdeploy/turbomind/_turbomind*.so
# 与 lmdeploy/turbomind/lib/libturbomind_nccl_stub.so。
# 说明：目标架构固定为 89-real（Ada / RTX 4090），由 NVIDIA ubuntu2404 仓库安装
# CUDA 12.8 toolkit；NCCL 来自 pip wheel nvidia-nccl-cu12（>=2.30.4），其 wheel 自带
# nccl.h/nccl_device.h 与 libnccl.so.2。构建机无 GPU，冒烟只做 dlopen/装载校验。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

WORK_DIR="$(pwd)/_lmdeploy_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/lmdeploy"
BUILD_DIR="$WORK_DIR/build"
VENV_DIR="$WORK_DIR/venv"
STAGE_DIR="$WORK_DIR/stage"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
nproc
free -h
df -h /

echo "==== 1. 安装基础依赖与 CUDA 12.8 toolkit ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl wget gnupg2 git \
  build-essential ninja-build file pkg-config \
  python3 python3-dev python3-venv
sudo apt-get clean
keyring_deb="$WORK_DIR/cuda-keyring.deb"
curl -fsSL -o "$keyring_deb" \
  "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb"
sudo dpkg -i "$keyring_deb"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends cuda-toolkit-12-8
sudo apt-get clean

if [ -x /usr/local/cuda-12.8/bin/nvcc ]; then
  export CUDA_HOME=/usr/local/cuda-12.8
elif [ -x /usr/local/cuda/bin/nvcc ]; then
  export CUDA_HOME=/usr/local/cuda
else
  echo "FATAL: 未找到 nvcc（CUDA 12.8 toolkit 安装异常）" >&2
  ls -la /usr/local || true
  exit 1
fi
export PATH="$CUDA_HOME/bin:$PATH"
export LD_LIBRARY_PATH="$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
nvcc --version | tail -n 2
cmake --version | sed -n '1p'
gcc --version | sed -n '1p'

echo "==== 2. 解析最新稳定版本并取源码 ===="
stable_tag="$(git ls-remote --tags --refs https://github.com/InternLM/lmdeploy.git 'v*' \
  | awk '{print $2}' | sed 's#refs/tags/##' \
  | grep -E '^v[0-9]+(\.[0-9]+)+$' | sort -V | tail -n 1 || true)"
if [ -n "$stable_tag" ]; then
  echo "INFO: 最新稳定 tag=${stable_tag}"
  git clone --quiet --depth=1 --branch "$stable_tag" https://github.com/InternLM/lmdeploy.git "$SRC_DIR"
else
  echo "WARN: 未解析到稳定 tag，回退到默认分支"
  git clone --quiet --depth=1 https://github.com/InternLM/lmdeploy.git "$SRC_DIR"
fi
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
if [ -n "$stable_tag" ]; then
  version="$stable_tag"
else
  version="$(git describe --tags --always 2>/dev/null || echo "$commit")"
fi
echo "PASS: source ready version=${version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"
printf '%s\n' "$version" >"$LOG_DIR/version.txt"

echo "==== 3. 创建 venv 并安装 Python/NCCL 依赖 ===="
python3 -m venv "$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
export PIP_DISABLE_PIP_VERSION_CHECK=1
python --version
python -m pip install --quiet --upgrade pip setuptools wheel
python -m pip install --quiet \
  'pybind11>=2.13.6' \
  'nvidia-nccl-cu12>=2.30.4' \
  nvidia-cuda-runtime-cu12 \
  nvidia-cublas-cu12 \
  nvidia-curand-cu12

SITE_PKGS="$(python -c 'import site; print(site.getsitepackages()[0])')"
NCCL_DIR="$(python -c "import importlib.util; print(importlib.util.find_spec('nvidia.nccl').submodule_search_locations[0])")"
if [ ! -f "$NCCL_DIR/include/nccl_device.h" ] || [ ! -d "$NCCL_DIR/include/nccl_device" ]; then
  echo "FATAL: pip nvidia-nccl-cu12 缺少 NCCL device API 头文件（$NCCL_DIR/include）" >&2
  ls -la "$NCCL_DIR" "$NCCL_DIR/include" 2>/dev/null || true
  exit 1
fi
nccl_ver="$(sed -n 's/^#define NCCL_MAJOR //p' "$NCCL_DIR/include/nccl.h" | head -n1).$(sed -n 's/^#define NCCL_MINOR //p' "$NCCL_DIR/include/nccl.h" | head -n1).$(sed -n 's/^#define NCCL_PATCH //p' "$NCCL_DIR/include/nccl.h" | head -n1)"
echo "INFO: NCCL include=$NCCL_DIR/include version=${nccl_ver}"
printf 'nccl=%s\n' "$nccl_ver" >"$LOG_DIR/nccl-version.txt"
export LD_LIBRARY_PATH="$CUDA_HOME/lib64:$NCCL_DIR/lib:$SITE_PKGS/nvidia/cuda_runtime/lib:$SITE_PKGS/nvidia/cublas/lib:$SITE_PKGS/nvidia/curand/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
PYBIND11_DIR="$(python -m pybind11 --cmakedir)"
echo "INFO: pybind11_DIR=${PYBIND11_DIR}"

echo "==== 4. CMake 配置 TurboMind（CUDA arch=89-real, BUILD_MULTI_GPU=ON）===="
jobs="${LMDEPLOY_JOBS:-3}"
cfg_log="$LOG_DIR/lmdeploy-configure.log"
cfg_start="$(date -u +%s)"
set +e
cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_CUDA_COMPILER="$CUDA_HOME/bin/nvcc" \
  -DCUDAToolkit_ROOT="$CUDA_HOME" \
  -DCUDA_TOOLKIT_ROOT_DIR="$CUDA_HOME" \
  -DCMAKE_CUDA_ARCHITECTURES=89-real \
  -DNVCC_THREADS=4 \
  -DPython3_ROOT_DIR="$VENV_DIR" \
  -DPython3_EXECUTABLE="$VENV_DIR/bin/python" \
  -DPYTHON_EXECUTABLE="$VENV_DIR/bin/python" \
  -Dpybind11_DIR="$PYBIND11_DIR" \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILD_PY_FFI=ON \
  -DBUILD_MULTI_GPU=ON \
  -DUSE_NVTX=ON \
  -DBUILD_TEST=OFF >"$cfg_log" 2>&1
cfg_rc=$?
set -e
cfg_end="$(date -u +%s)"
echo "INFO: configure exit=${cfg_rc} elapsed=$((cfg_end - cfg_start))s"
if [ "$cfg_rc" -ne 0 ]; then
  tail -n 200 "$cfg_log"
  echo "FATAL: LMDeploy CMake 配置失败（exit=${cfg_rc}）" >&2
  exit "$cfg_rc"
fi
if ! grep -q 'NCCL version:' "$cfg_log"; then
  tail -n 200 "$cfg_log"
  echo "FATAL: CMake 未成功检测到 NCCL" >&2
  exit 1
fi
grep -E 'Found NCCL|NCCL version:|Building with CUDA archs|pybind11_DIR|Python3|DeepEP|gloo' "$cfg_log" | sed -n '1,80p' || true
tail -n 20 "$cfg_log" || true

echo "==== 5. 编译 _turbomind ===="
build_log="$LOG_DIR/lmdeploy-build.log"
build_start="$(date -u +%s)"
set +e
cmake --build "$BUILD_DIR" --target _turbomind --parallel "$jobs" >"$build_log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
echo "INFO: build exit=${build_rc} elapsed=$((build_end - build_start))s"
df -h /
free -h
if [ "$build_rc" -ne 0 ]; then
  tail -n 300 "$build_log"
  echo "FATAL: LMDeploy _turbomind 编译失败（exit=${build_rc}）" >&2
  exit "$build_rc"
fi
tail -n 30 "$build_log" || true

so_src="$(find "$SRC_DIR/lmdeploy/turbomind" -maxdepth 1 -name '_turbomind*.so' | head -n 1)"
stub_src="$SRC_DIR/lmdeploy/turbomind/lib/libturbomind_nccl_stub.so"
if [ -z "$so_src" ] || [ ! -f "$so_src" ]; then
  echo "FATAL: 未生成 _turbomind*.so" >&2
  find "$SRC_DIR/lmdeploy/turbomind" -maxdepth 3 -ls | sed -n '1,80p' || true
  exit 1
fi
if [ ! -f "$stub_src" ]; then
  echo "FATAL: 未生成 libturbomind_nccl_stub.so" >&2
  find "$SRC_DIR/lmdeploy/turbomind" -maxdepth 3 -ls | sed -n '1,80p' || true
  exit 1
fi
ls -lh "$so_src" "$stub_src"
file "$so_src" "$stub_src" || true
readelf -d "$so_src" | grep -E 'RPATH|RUNPATH|NEEDED' || true

echo "==== 6. 产物冒烟（dlopen，不 import lmdeploy/torch）===="
# 运行环境若没有 NVIDIA 驱动（无 libcuda.so.1），仅冒烟阶段用 CUDA toolkit 的
# libcuda.so stub 建立 libcuda.so.1 符号链接用于装载校验；真实执行仍需驱动。
if ! ldconfig -p 2>/dev/null | grep -q 'libcuda\.so\.1'; then
  stub_cuda="$(find "$CUDA_HOME" -path '*/stubs/libcuda.so' 2>/dev/null | head -n 1 || true)"
  if [ -n "$stub_cuda" ]; then
    mkdir -p "$WORK_DIR/smoke-libs"
    ln -sf "$stub_cuda" "$WORK_DIR/smoke-libs/libcuda.so.1"
    export LD_LIBRARY_PATH="$WORK_DIR/smoke-libs:$LD_LIBRARY_PATH"
    echo "INFO: 未检测到 NVIDIA 驱动，冒烟阶段使用 stub libcuda.so.1（$stub_cuda）"
  fi
fi
cat >"$WORK_DIR/smoke_turbomind.py" <<'PY'
import importlib.util
import sys

path = sys.argv[1]
spec = importlib.util.spec_from_file_location("_turbomind", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
names = [n for n in dir(mod) if not n.startswith("__")]
print("PASS: _turbomind dlopen ok, exported symbols:", len(names))
print("sample symbols:", ", ".join(sorted(names)[:12]))
PY
smoke_log="$LOG_DIR/lmdeploy-smoke.log"
set +e
python "$WORK_DIR/smoke_turbomind.py" "$so_src" >"$smoke_log" 2>&1
smoke_rc=$?
set -e
cat "$smoke_log"
if [ "$smoke_rc" -ne 0 ] || ! grep -q 'PASS: _turbomind dlopen ok' "$smoke_log"; then
  echo "FATAL: _turbomind dlopen 冒烟失败（exit=${smoke_rc}）" >&2
  exit 1
fi
echo "PASS: _turbomind 动态链接与扩展装载正常"

echo "==== 7. 归档 ===="
mkdir -p "$STAGE_DIR/lmdeploy/turbomind/lib"
cp "$so_src" "$STAGE_DIR/lmdeploy/turbomind/"
cp "$stub_src" "$STAGE_DIR/lmdeploy/turbomind/lib/"
cat >"$STAGE_DIR/README.txt" <<EOF
LMDeploy TurboMind prebuilt extension (${version})
- layout: lmdeploy/turbomind/_turbomind*.so + lmdeploy/turbomind/lib/libturbomind_nccl_stub.so
- CUDA architecture: 89-real (Ada / SM89 only)
- built with CUDA 12.8 toolkit; NCCL ${nccl_ver} (pip nvidia-nccl-cu12)
- RPATH expects site-packages layout: ../../nvidia/{nccl,cuda_runtime,cublas,curand}/lib
- requires NVIDIA driver (libcuda.so.1) and GPU at runtime; no torch/lmdeploy pure-Python package bundled
EOF
pkg_name="lmdeploy-turbomind-${version}-linux-x86_64.tar.gz"
pkg="$ART_DIR/$pkg_name"
tar -C "$STAGE_DIR" -czf "$pkg" lmdeploy README.txt
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
printf '%s\n' "$version" >"$ART_DIR/version.txt"
{
  echo "project=InternLM/lmdeploy"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "scope=TurboMind _turbomind extension only (single arch sm_89/Ada); no full wheel or Python package"
  echo "cuda_architecture=89-real"
  echo "cuda_toolkit=$(nvcc --version | tail -n 1)"
  echo "nccl=${nccl_ver}"
  echo "python=$(python --version)"
  echo "pybind11=$(python -c 'import pybind11; print(pybind11.__version__)')"
  echo "cmake=$(cmake --version | sed -n '1p')"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "jobs=${jobs}"
  echo "smoke=dlopen only (no GPU execution; stub libcuda.so.1 used when driver absent)"
  echo "build_seconds=$((build_end - build_start))"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- "$pkg_name" version.txt revision.txt build-info.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: LMDeploy TurboMind 源码编译完成"
