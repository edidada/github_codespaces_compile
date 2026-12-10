#!/bin/bash
# QEMU（qemu/qemu）源码构建：x86_64 / i386 / aarch64 / arm 四个 softmmu 目标 + qemu-img 等工具。
#
# 只做 user-visible 的系统级模拟器与镜像工具，不构建 docs 与 GTK/SPICE 前端：
# runner 上没有 X，界面类前端编了也用不了；qemu-system-* 走 -nographic / VNC 即可。
# 版本默认解析上游最新的稳定 tag（vX.Y.Z），可用 QEMU_REF 覆盖成 master。
set -euo pipefail

QEMU_REF="${QEMU_REF:-}"
REPO_URL="${REPO_URL:-https://github.com/qemu/qemu.git}"
TARGETS="${TARGETS:-x86_64-softmmu,i386-softmmu,aarch64-softmmu,arm-softmmu}"
WORK="${WORK:-${HOME}/qemu-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_qemu_build/artifacts"
PREFIX="${WORK}/prefix"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# ---------------------------------------------------------------- 0. 解析版本
if [ -z "${QEMU_REF}" ]; then
  QEMU_REF="$(git ls-remote --tags --refs "${REPO_URL}" \
    | sed 's#.*refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V | tail -1)"
  [ -n "${QEMU_REF}" ] || { echo "FATAL: 解析不到 QEMU 稳定 tag" >&2; exit 1; }
fi

echo "==== 构建参数 ===="
echo "QEMU_REF  = ${QEMU_REF}"
echo "TARGETS   = ${TARGETS}"
echo "PREFIX    = ${PREFIX}"
echo "================"

# ---------------------------------------------------------------- 1. 依赖
log "安装构建依赖"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git build-essential pkg-config zip unzip xz-utils \
  ninja-build python3 python3-venv python3-pip \
  libglib2.0-dev libpixman-1-dev zlib1g-dev \
  libslirp-dev libfdt-dev libcapstone-dev liburing-dev \
  libaio-dev libgcrypt20-dev >/dev/null
# Ubuntu 22.04 自带的 meson 太旧，QEMU 新版要求 meson >= 1.3，用 pip 装一份到 /usr/local
sudo -H python3 -m pip install --quiet --upgrade 'meson>=1.3' >/dev/null 2>&1 || true
hash -r
log "meson $(meson --version) / ninja $(ninja --version) / python $(python3 -V 2>&1 | awk '{print $2}')"

# ---------------------------------------------------------------- 2. 源码
log "克隆 ${REPO_URL} (${QEMU_REF})"
rm -rf "${WORK}"
mkdir -p "${WORK}"
git -c core.autocrlf=false clone --filter=blob:none --depth 1 --single-branch \
  --branch "${QEMU_REF}" "${REPO_URL}" "${WORK}/src"
cd "${WORK}/src"
COMMIT="$(git rev-parse HEAD)"
VER="$(cat VERSION 2>/dev/null || echo "${QEMU_REF}")"
log "commit ${COMMIT} VERSION=${VER}"

# ---------------------------------------------------------------- 3. 配置与构建
log "configure（target-list=${TARGETS}）"
./configure --prefix="${PREFIX}" \
  --target-list="${TARGETS}" \
  --disable-docs

log "ninja -j$(nproc)"
ninja -C build -j"$(nproc)"

log "ninja install"
ninja -C build install

# ---------------------------------------------------------------- 4. 验证
log "冒烟测试"
for b in qemu-system-x86_64 qemu-system-i386 qemu-system-aarch64 qemu-system-arm qemu-img; do
  [ -x "${PREFIX}/bin/${b}" ] || { echo "FATAL: 缺少 ${PREFIX}/bin/${b}" >&2; exit 1; }
done
"${PREFIX}/bin/qemu-system-x86_64" --version
"${PREFIX}/bin/qemu-system-aarch64" --version | head -1
"${PREFIX}/bin/qemu-img" --version

# 真的造一个 qcow2 镜像并读回来
"${PREFIX}/bin/qemu-img" create -f qcow2 "${WORK}/smoke.qcow2" 16M
"${PREFIX}/bin/qemu-img" info "${WORK}/smoke.qcow2" | tee "${WORK}/qemu-img-info.txt"

# 机器类型表能列出来，说明设备模型注册正常
"${PREFIX}/bin/qemu-system-x86_64" -machine help | head -5 | tee "${WORK}/machines.txt"

# ---------------------------------------------------------------- 5. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin" "${ARTIFACT_DIR}/share"

for b in qemu-system-x86_64 qemu-system-i386 qemu-system-aarch64 qemu-system-arm \
         qemu-img qemu-io qemu-nbd qemu-storage-daemon; do
  [ -x "${PREFIX}/bin/${b}" ] || continue
  cp -f "${PREFIX}/bin/${b}" "${ARTIFACT_DIR}/bin/"
  strip --strip-unneeded "${ARTIFACT_DIR}/bin/${b}" 2>/dev/null || true
done
cp -a "${PREFIX}/share/." "${ARTIFACT_DIR}/share/" 2>/dev/null || true
cp -f LICENSE COPYING README.rst "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f "${WORK}/qemu-img-info.txt" "${WORK}/machines.txt" "${ARTIFACT_DIR}/" 2>/dev/null || true

{
  echo "project=qemu/qemu"
  echo "ref=${QEMU_REF}"
  echo "commit=${COMMIT}"
  echo "version=${VER}"
  echo "targets=${TARGETS}"
  echo "build_host=$(uname -s)-$(uname -m) glibc=$(ldd --version | head -1 | awk '{print $NF}')"
  echo "--- qemu-system-x86_64 --version ---"
  "${PREFIX}/bin/qemu-system-x86_64" --version 2>&1 || true
} >"${ARTIFACT_DIR}/VERSION.txt"

cd "${ARTIFACT_DIR}"
tar -czf "${REPOSITORY_ROOT}/_qemu_build/qemu-${VER}-linux-x64.tar.gz" \
  bin share VERSION.txt COPYING LICENSE README.rst qemu-img-info.txt machines.txt 2>/dev/null || true
tar -cJf "${REPOSITORY_ROOT}/_qemu_build/qemu-${VER}-linux-x64.tar.xz" \
  bin VERSION.txt COPYING 2>/dev/null || true

log "产物清单："
find "${REPOSITORY_ROOT}/_qemu_build" -type f -printf '%12s  %p\n' | sort -k2
