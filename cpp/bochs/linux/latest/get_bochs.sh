#!/bin/bash
# Bochs（bochs-emu/Bochs）源码构建：bochs 模拟器 + bximage 等配套工具 + BIOS/键盘映射等运行期数据。
#
# 上游仓库根目录是 bochs/ bochs-testing/ bochs-performance/ 三个子树，
# 真正的构建根是 bochs/，configure 已经预生成在树里（不需要 autoreconf）。
# 配置项照抄上游 .conf.linux 的 normal 方案，再补 headless runner 需要的
# x11 / sdl2 / term / nogui 四种显示后端，运行时用 display_library 选。
set -euo pipefail

BOCHS_REF="${BOCHS_REF:-REL_3_1_FINAL}"
REPO_URL="${REPO_URL:-https://github.com/bochs-emu/Bochs.git}"
WORK="${WORK:-${HOME}/bochs-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_bochs_build/artifacts"
PREFIX="${WORK}/prefix"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "BOCHS_REF = ${BOCHS_REF}"
echo "WORK      = ${WORK}"
echo "PREFIX    = ${PREFIX}"
echo "================"

# ---------------------------------------------------------------- 1. 依赖
log "安装构建依赖"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git build-essential pkg-config zip unzip xz-utils \
  libx11-dev libxrandr-dev libxpm-dev \
  libsdl2-dev \
  libncurses-dev libreadline-dev >/dev/null
log "gcc: $(gcc -dumpversion) / sdl2: $(sdl2-config --version 2>/dev/null || echo 无)"

# ---------------------------------------------------------------- 2. 源码
log "克隆 ${REPO_URL} (${BOCHS_REF})"
rm -rf "${WORK}"
mkdir -p "${WORK}"
git -c core.autocrlf=false clone --filter=blob:none --depth 1 --single-branch \
  --branch "${BOCHS_REF}" "${REPO_URL}" "${WORK}/src"
cd "${WORK}/src"
COMMIT="$(git rev-parse HEAD)"
VER="$(git describe --tags --abbrev=0 2>/dev/null || echo "${BOCHS_REF}")"
log "commit ${COMMIT} version=${VER}"

[ -x bochs/configure ] || { echo "FATAL: bochs/configure 不存在，上游布局变了" >&2; exit 1; }

# ---------------------------------------------------------------- 3. 配置与构建
cd bochs
# 参数取自上游 .conf.linux 的 normal 方案（发布用 RPM 配置），GUI 改成四种后端全开
log "configure"
./configure --prefix="${PREFIX}" \
  --enable-sb16 \
  --enable-ne2000 \
  --enable-all-optimizations \
  --enable-cpu-level=6 \
  --enable-3dnow \
  --enable-x86-64 \
  --enable-vmx=2 \
  --enable-svm \
  --enable-avx \
  --enable-evex \
  --enable-cet \
  --enable-fred \
  --enable-pci \
  --enable-clgd54xx \
  --enable-geforce \
  --enable-voodoo \
  --enable-usb \
  --enable-usb-ohci \
  --enable-usb-ehci \
  --enable-usb-xhci \
  --enable-busmouse \
  --enable-es1370 \
  --enable-e1000 \
  --enable-show-ips \
  --enable-debugger \
  --enable-debugger-gui \
  --with-x11 --with-sdl2 --with-term --with-nogui

log "make -j$(nproc)"
make -j"$(nproc)"
log "make install"
make install

# ---------------------------------------------------------------- 4. 验证
log "冒烟测试"
[ -x "${PREFIX}/bin/bochs" ] || { echo "FATAL: 没有生成 bochs 可执行文件" >&2; exit 1; }
file "${PREFIX}/bin/bochs"
ls "${PREFIX}/share/bochs" | head -8

# bximage 造一个 16MB 硬盘镜像，验证工具链真的能跑
BXIMG=""
for c in "${PREFIX}/bin/bximage" ./bximage ./misc/bximage; do
  [ -x "$c" ] && { BXIMG="$c"; break; }
done
if [ -n "${BXIMG}" ]; then
  log "bximage 生成测试镜像（$(basename "${BXIMG}")）"
  "${BXIMG}" -q -hd=16 -func=create -imgmode=flat "${WORK}/test.img" >"${WORK}/bximage.log" 2>&1 || {
    echo "WARN: bximage 非交互调用失败，参数可能随版本变化" >&2
    cat "${WORK}/bximage.log" >&2 || true
  }
  [ -f "${WORK}/test.img" ] && log "test.img = $(stat -c%s "${WORK}/test.img") 字节"
else
  log "WARN: 没找到 bximage，跳过镜像测试"
fi

# ---------------------------------------------------------------- 5. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}"
cp -a "${PREFIX}/." "${ARTIFACT_DIR}/"
cp -f ../LICENSE "${ARTIFACT_DIR}/LICENSE" 2>/dev/null || true
cp -f CHANGES README "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f "${WORK}/bximage.log" "${ARTIFACT_DIR}/" 2>/dev/null || true

{
  echo "project=bochs-emu/Bochs"
  echo "ref=${BOCHS_REF}"
  echo "commit=${COMMIT}"
  echo "version=${VER}"
  echo "build_host=$(uname -s)-$(uname -m)"
  echo "gcc=$(gcc --version | head -1)"
  echo "gui=x11,sdl2,term,nogui"
  echo "--- bin ---"
  ls -1 "${PREFIX}/bin"
} >"${ARTIFACT_DIR}/VERSION.txt"

cd "${ARTIFACT_DIR}"
tar -czf "${REPOSITORY_ROOT}/_bochs_build/bochs-${VER}-linux-x64.tar.gz" \
  bin share VERSION.txt LICENSE CHANGES README 2>/dev/null || true
zip -qr "${REPOSITORY_ROOT}/_bochs_build/bochs-${VER}-linux-x64.zip" bin share VERSION.txt

log "产物清单："
find "${REPOSITORY_ROOT}/_bochs_build" -type f -printf '%12s  %p\n' | sort -k2 | head -30
