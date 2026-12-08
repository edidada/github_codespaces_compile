#!/bin/bash
# MFlashKV（MiniMax-AI/MFlashKV）编译：CUDA 后端库 + 两个示例 + SSD target 内核模块。
#
# 上游只有两个加速器后端，都依赖厂商私有 SDK：
#   * CUDA 路径：需要 Hopper(sm_90) 及以上、DOCA GPUNetIO。编译不需要真卡，
#     nvcc 交叉编译到 sm_90 即可；DOCA 头文件/库从 NVIDIA 公开 apt 源拿
#     （linux.mellanox.com/public/repo/doca/3.4.1/ubuntu24.04/x86_64）。
#   * Ascend 路径：AArch64 + CANN/Bisheng + ACLSHMEM + HCCP + libRA/liburma，
#     全是昇腾私有件，托管 runner 拿不到，不在本流水线范围内。
#   * SSD target：mflashkv_target.ko 用 Linux 内核 build tree 编（OFED 置空走内核自带
#     rdma 头），target_ctl 是纯 C 工具；内核对得上才有 .ko，编不出来不致命。
set -euo pipefail

MF_REF="${MF_REF:-main}"
REPO_URL="${REPO_URL:-https://github.com/MiniMax-AI/MFlashKV.git}"
ARCH="${ARCH:-sm_90}"
DEPTH="${DEPTH:-256}"
DOCA_VERSION="${DOCA_VERSION:-3.4.1}"
DOCA_DISTRO="${DOCA_DISTRO:-ubuntu24.04}"
WORK="${WORK:-${HOME}/mflashkv-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_mflashkv_build/artifacts"
DOCA_REPO_BASE="https://linux.mellanox.com/public/repo/doca/${DOCA_VERSION}/${DOCA_DISTRO}/x86_64"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "MF_REF      = ${MF_REF}"
echo "ARCH/DEPTH  = ${ARCH} / ${DEPTH}"
echo "DOCA        = ${DOCA_VERSION} (${DOCA_DISTRO})"
echo "WORK        = ${WORK}"
echo "=================="

# ---------------------------------------------------------------- 1. 依赖
log "安装基础依赖"
sudo apt-get update -qq
for pkg in build-essential git curl zip unzip pkg-config \
           libibverbs-dev librdmacm-dev libnl-3-dev libnl-route-3-dev \
           rdma-core ibverbs-utils libibverbs1; do
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkg}" >/dev/null 2>&1 \
    || log "WARN: apt 装 ${pkg} 失败"
done
# -lmlx5 需要一个不带版本号的符号链接，Ubuntu 的 libmlx5-1 不提供
if [ ! -e /usr/lib/x86_64-linux-gnu/libmlx5.so ]; then
  sudo apt-get install -y -qq libmlx5-1 >/dev/null 2>&1 || true
  if [ -e /usr/lib/x86_64-linux-gnu/libmlx5.so.1 ]; then
    sudo ln -sf /usr/lib/x86_64-linux-gnu/libmlx5.so.1 /usr/lib/x86_64-linux-gnu/libmlx5.so
  fi
fi

# ---------------------------------------------------------------- 2. DOCA
log "加入 NVIDIA DOCA ${DOCA_VERSION} 公开 apt 源"
curl -fsSL "${DOCA_REPO_BASE}/doca_keyring.gpg" -o /tmp/doca_keyring.gpg
sudo install -m 0644 /tmp/doca_keyring.gpg /usr/share/keyrings/doca-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/doca-keyring.gpg] ${DOCA_REPO_BASE}/ ./" \
  | sudo tee /etc/apt/sources.list.d/doca.list >/dev/null
sudo apt-get update -qq -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/doca.list \
  -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 || log "WARN: DOCA 源 update 失败"
DOCA_PKGS="libdoca-sdk-common-dev libdoca-sdk-verbs-dev libdoca-sdk-gpunetio-dev doca-sdk-common doca-sdk-verbs doca-sdk-gpunetio"
for pkg in ${DOCA_PKGS}; do
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkg}" >/tmp/doca-apt.log 2>&1 \
    || log "WARN: DOCA 包 ${pkg} 安装失败（$(tail -1 /tmp/doca-apt.log))"
done
DOCA_DIR="${DOCA_DIR:-/opt/mellanox/doca}"
if [ ! -d "${DOCA_DIR}/include" ]; then
  for d in /opt/mellanox/doca /usr/include/doca /opt/mellanox/doca/include; do
    [ -f "${d}/doca_gpunetio_dev_verbs.cuh" ] && DOCA_DIR="$(dirname "$d")"
  done
fi
log "DOCA 头文件目录：${DOCA_DIR}"
ls "${DOCA_DIR}/include" 2>/dev/null | head -5 || log "WARN: 没找到 DOCA 头文件"

# ---------------------------------------------------------------- 3. CUDA
CUDA_DIR="${CUDA_DIR:-}"
if [ -z "${CUDA_DIR}" ]; then
  if command -v nvcc >/dev/null 2>&1; then
    CUDA_DIR="$(dirname "$(dirname "$(command -v nvcc)")")"
  elif [ -x /usr/local/cuda/bin/nvcc ]; then
    CUDA_DIR=/usr/local/cuda
  fi
fi
if [ -z "${CUDA_DIR}" ] || [ ! -x "${CUDA_DIR}/bin/nvcc" ]; then
  log "runner 没带 nvcc，从 NVIDIA 源装 CUDA toolkit"
  curl -fsSL "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb" -o /tmp/cuda-keyring.deb
  sudo dpkg -i /tmp/cuda-keyring.deb >/dev/null
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cuda-toolkit-12-6 >/tmp/cuda-apt.log 2>&1 \
    || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cuda-toolkit-12-5 >/tmp/cuda-apt.log 2>&1 \
    || log "WARN: CUDA toolkit 安装失败"
  CUDA_DIR=/usr/local/cuda
fi
log "CUDA：$("${CUDA_DIR}/bin/nvcc" --version 2>/dev/null | tail -2 | head -1 || echo 未知)"
g++ --version | head -1

# ---------------------------------------------------------------- 4. 取源码
log "克隆上游 ${REPO_URL} (${MF_REF})"
rm -rf "${WORK}"
mkdir -p "${WORK}"
git -c core.autocrlf=false clone --depth 1 --single-branch --branch "${MF_REF}" "${REPO_URL}" "${WORK}/src" \
  || { log "分支 ${MF_REF} 不存在，退回默认分支"; git -c core.autocrlf=false clone --depth 1 "${REPO_URL}" "${WORK}/src"; }
cd "${WORK}/src"
log "commit $(git rev-parse --short HEAD) / $(git log -1 --format=%cd --date=short)"

# ---------------------------------------------------------------- 5. CUDA 库
log "make cuda（ARCH=${ARCH} DEPTH=${DEPTH}）"
CUDA_BUILD="${WORK}/src/build/cuda/${ARCH// /+}/d${DEPTH}"
if make -j"$(nproc)" cuda ARCH="${ARCH}" DEPTH="${DEPTH}" CUDA="${CUDA_DIR}" DOCA="${DOCA_DIR}"; then
  log "CUDA 后端编译成功"
  CUDA_OK=1
else
  log "WARN: CUDA 后端编译失败（缺 DOCA/GPU 侧头文件时属预期）"
  CUDA_OK=0
fi
ls -R "${CUDA_BUILD}" 2>/dev/null | head -20 || true

# ---------------------------------------------------------------- 6. SSD target
log "编译 SSD target（内核模块 + target_ctl）"
KDIR="/lib/modules/$(uname -r)/build"
if [ ! -d "${KDIR}" ]; then
  log "装 linux-headers-$(uname -r)"
  sudo apt-get install -y -qq "linux-headers-$(uname -r)" >/tmp/hdr.log 2>&1 \
    || log "WARN: 内核头安装失败（$(uname -r)）"
fi
KO_OK=0
if [ -d "${KDIR}" ]; then
  # OFED 置空 -> 走内核自带 rdma/ib_verbs.h，不依赖 Mellanox OFED 树
  if make -C target TRANSPORT=verbs OFED= >"${WORK}/kernel_module.log" 2>&1 ; then
    KO_OK=1
    log "内核模块 mflashkv_target.ko 编译成功"
  else
    log "WARN: 内核模块编译失败（上游用 OFED 专有 API，内核自带 rdma 头签名不同）"
    tail -20 "${WORK}/kernel_module.log" || true
  fi
else
  log "WARN: 没有匹配 $(uname -r) 的内核 build tree，跳过 .ko"
  echo "no kernel build tree for $(uname -r)" > "${WORK}/kernel_module.log"
fi
# target_ctl 不依赖内核头，单独编，必须成功
gcc -std=gnu11 -O2 -Wall -Wextra -Iinclude target/target_ctl.c -o "${WORK}/target_ctl"
log "target_ctl 编译成功"

# ---------------------------------------------------------------- 7. 收产物
mkdir -p "${ARTIFACT_DIR}/cuda"
if [ "${CUDA_OK}" = "1" ]; then
  cp -f "${CUDA_BUILD}"/*.a "${CUDA_BUILD}"/read "${CUDA_BUILD}"/write "${ARTIFACT_DIR}/cuda/" 2>/dev/null || true
fi
cp -f "${WORK}/target_ctl" "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f "${WORK}/kernel_module.log" "${ARTIFACT_DIR}/" 2>/dev/null || true
[ "${KO_OK}" = "1" ] && cp -f target/mflashkv_target.ko "${ARTIFACT_DIR}/" || true
cp -f README.md API_IOLINK.md DESIGN.md "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f src/cuda/Makefile "${ARTIFACT_DIR}/cuda/" 2>/dev/null || true
{
  echo "commit=$(git rev-parse HEAD)"
  echo "ref=${MF_REF}"
  echo "cuda_ok=${CUDA_OK} arch=${ARCH} depth=${DEPTH}"
  echo "kernel_module_ok=${KO_OK} kernel=$(uname -r)"
  echo "doca=${DOCA_VERSION} doca_dir=${DOCA_DIR}"
  "${CUDA_DIR}/bin/nvcc" --version 2>/dev/null | tail -2 || true
} > "${ARTIFACT_DIR}/BUILD_INFO.txt"

# 只允许 CUDA 或内核模块其中一路失败；两路全失败说明环境没对上，直接判失败
if [ "${CUDA_OK}" = "0" ] && [ "${KO_OK}" = "0" ]; then
  echo "FATAL: CUDA 库与内核模块都没编出来" >&2
  exit 1
fi

log "产物清单："
find "${ARTIFACT_DIR}" -type f -printf '%10s  %p\n' | sort -k2
