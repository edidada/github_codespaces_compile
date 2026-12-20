#!/usr/bin/env bash
#
# TensorRT-LLM（NVIDIA/TensorRT-LLM）FMHA_v2 独立核函数 Linux x86_64 源码编译（范围限定）。
# 说明：完整 TensorRT-LLM 构建需要 CUDA 13.0+ / NCCL 2.29 / MPI / PyTorch / GPU 且体积与耗时
# 远超 GitHub 托管 runner（4 vCPU / 16GB / 无 GPU / 6h 上限）；这里只对 cpp/kernels/fmha_v2
# 这个独立子组件做稀疏浅克隆与编译：
#   FMHA_FILTER_ARCH=89 ENABLE_SM89_QMMA=1 python3 setup.py
# 生成 SM89 的 kernel 清单/API 头与 print_traits.exe，再 make all 构建 bin/fmha.exe、
# bin/fmhca.exe（仅需 CUDA toolkit 12.x，无 torch 依赖）。构建机无 GPU，只做 ELF/ldd/
# 生成文件校验，不执行 GPU 内核；产物仅包含该子组件二进制与生成头。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

WORK_DIR="$(pwd)/_tensorrt_llm_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/tensorrt-llm"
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
  build-essential make file binutils \
  python3 python3-minimal unzip xz-utils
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
gcc --version | sed -n '1p'
g++ --version | sed -n '1p'
make --version | sed -n '1p'
python3 --version

echo "==== 2. 稀疏浅克隆 TensorRT-LLM 的 cpp/kernels/fmha_v2 ===="
git clone --quiet --filter=blob:none --sparse --depth=1 \
  https://github.com/NVIDIA/TensorRT-LLM.git "$SRC_DIR"
cd "$SRC_DIR"
git sparse-checkout set cpp/kernels/fmha_v2
commit_full="$(git rev-parse HEAD)"
commit="$(git rev-parse --short HEAD)"
version="$(git show "HEAD:tensorrt_llm/version.py" 2>/dev/null \
  | sed -n 's/^__version__[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' | head -n 1 || true)"
version="${version:-$commit}"
echo "PASS: source ready version=${version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"
printf '%s\n' "$version" >"$LOG_DIR/version.txt"
cd "$SRC_DIR/cpp/kernels/fmha_v2"
ls -la | sed -n '1,40p'

echo "==== 3. 生成 SM89 kernel 清单/API 头（FMHA_FILTER_ARCH=89, ENABLE_SM89_QMMA=1）===="
export CUDA_PATH="$CUDA_HOME"
export ENABLE_SM89_QMMA=1
export FMHA_FILTER_ARCH=89
gen_log="$LOG_DIR/fmha-generate.log"
gen_start="$(date -u +%s)"
set +e
python3 setup.py >"$gen_log" 2>&1
gen_rc=$?
set -e
gen_end="$(date -u +%s)"
echo "INFO: setup.py exit=${gen_rc} elapsed=$((gen_end - gen_start))s"
tail -n 30 "$gen_log" || true
if [ "$gen_rc" -ne 0 ]; then
  tail -n 200 "$gen_log"
  echo "FATAL: FMHA_v2 setup.py 生成失败（exit=${gen_rc}）" >&2
  exit "$gen_rc"
fi
for f in \
  generated/makefile \
  generated/fmha_cubin.h \
  generated/fmha_cubin.cpp \
  generated/fused_multihead_attention_api.h \
  generated/fused_multihead_cross_attention_api.h \
  bin/print_traits.exe; do
  if [ ! -e "$f" ]; then
    echo "FATAL: setup.py 未生成 $f" >&2
    find generated bin -maxdepth 2 -ls 2>/dev/null | sed -n '1,80p' || true
    exit 1
  fi
done
generated_files="$(find generated -maxdepth 1 -type f | wc -l)"
makefile_lines="$(wc -l < generated/makefile)"
echo "PASS: FMHA_v2 生成完成 generated_files=${generated_files} makefile_lines=${makefile_lines}"

echo "==== 4. 编译 bin/fmha.exe 与 bin/fmhca.exe ===="
export CUDA="$CUDA_HOME"
jobs="${FMHA_JOBS:-4}"
build_log="$LOG_DIR/fmha-build.log"
build_start="$(date -u +%s)"
set +e
make -j"$jobs" all >"$build_log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
echo "INFO: make all exit=${build_rc} elapsed=$((build_end - build_start))s"
df -h /
free -h
if [ "$build_rc" -ne 0 ]; then
  tail -n 300 "$build_log"
  echo "FATAL: FMHA_v2 make all 失败（exit=${build_rc}）" >&2
  exit "$build_rc"
fi
tail -n 20 "$build_log" || true

for b in bin/fmha.exe bin/fmhca.exe; do
  if [ ! -x "$b" ]; then
    echo "FATAL: 未生成可执行文件 $b" >&2
    ls -la bin || true
    exit 1
  fi
done

echo "==== 5. 产物校验（ELF / ldd / 生成头）===="
for b in bin/fmha.exe bin/fmhca.exe; do
  if ! file "$b" | grep -q 'ELF 64-bit'; then
    file "$b"
    echo "FATAL: $b 不是 64 位 ELF" >&2
    exit 1
  fi
  ldd_log="$LOG_DIR/$(basename "$b").ldd"
  if ! ldd "$b" >"$ldd_log" 2>&1; then
    cat "$ldd_log"
    echo "FATAL: $b ldd 失败" >&2
    exit 1
  fi
  if grep -q 'not found' "$ldd_log"; then
    cat "$ldd_log"
    echo "FATAL: $b 存在缺失动态库" >&2
    exit 1
  fi
  ls -lh "$b"
  file "$b"
  sed -n '1,12p' "$ldd_log"
  echo "PASS: $b ELF/动态链接校验通过"
done
echo "PASS: FMHA_v2 编译与产物校验完成（无 GPU，未执行内核运行）"

echo "==== 6. 归档 ===="
mkdir -p "$STAGE_DIR/bin" "$STAGE_DIR/include"
cp bin/fmha.exe bin/fmhca.exe "$STAGE_DIR/bin/"
cp generated/fused_multihead_attention_api.h \
   generated/fused_multihead_cross_attention_api.h "$STAGE_DIR/include/"
cat >"$STAGE_DIR/README.txt" <<EOF
TensorRT-LLM FMHA_v2 standalone artifacts (${version}, commit ${commit})
Scope: only cpp/kernels/fmha_v2 was built (scoped standalone build; NOT the full TensorRT-LLM wheel).
Arch: SM89 (Ada), FMHA_FILTER_ARCH=89, ENABLE_SM89_QMMA=1
Contents: bin/fmha.exe, bin/fmhca.exe, include/fused_multihead_attention_api.h, include/fused_multihead_cross_attention_api.h
Built with CUDA 12.8 toolkit on a GPU-less runner; execution requires an NVIDIA GPU driver/card.
EOF
pkg_name="tensorrt-llm-fmha-v2-${version}-linux-x86_64.tar.gz"
pkg="$ART_DIR/$pkg_name"
tar -C "$STAGE_DIR" -czf "$pkg" bin include README.txt
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
printf '%s\n' "$version" >"$ART_DIR/version.txt"
{
  echo "project=NVIDIA/TensorRT-LLM"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "commit_full=${commit_full}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "scope=scoped standalone FMHA_v2 kernel build only (cpp/kernels/fmha_v2); full TensorRT-LLM wheel NOT built"
  echo "fmha_filter_arch=89"
  echo "enable_sm89_qmma=1"
  echo "target=gpu sm_89 (Ada)"
  echo "cuda_toolkit=$(nvcc --version | tail -n 1)"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "python=$(python3 --version)"
  echo "jobs=${jobs}"
  echo "generated_files=${generated_files}"
  echo "generated_makefile_lines=${makefile_lines}"
  echo "binaries=fmha.exe fmhca.exe"
  echo "smoke=ELF/ldd/generated-file checks only (no GPU execution on runner)"
  echo "setup_seconds=$((gen_end - gen_start))"
  echo "build_seconds=$((build_end - build_start))"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- "$pkg_name" version.txt revision.txt build-info.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: TensorRT-LLM FMHA_v2 范围限定源码编译完成"
