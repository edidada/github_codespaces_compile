#!/bin/bash
# Sealos（labring/sealos）源码构建：sealos CLI + sealctl + image-cri-shim + lvscare + sreg。
#
# 上游 2026 年重构过布局，根目录已经没有 Makefile：
#   CLI 与运维二进制的构建入口在 lifecycle/（module github.com/labring/sealos），
#   controllers / service / webhooks 是集群侧组件，各自独立 go.work，靠镜像交付，
#   不做单机产物，不在本流水线范围。
#
# 构建策略：
#   linux_amd64 —— 必须成功。sealos/sealctl 走 CGO_ENABLED=1 + extldflags '-static --static'，
#                  产物是静态链接的 glibc 二进制，跨发行版可直接跑。
#   linux_arm64 —— 上游 make 规则要求显式提供交叉 C 编译器（CC_linux_arm64），
#                  装了 gcc-aarch64-linux-gnu 才可能过；失败只告警，不影响 amd64 产物。
set -euo pipefail

SEALOS_REF="${SEALOS_REF:-main}"
REPO_URL="${REPO_URL:-https://github.com/labring/sealos.git}"
GO_VERSION="${GO_VERSION:-1.23.12}"
BINS="${BINS:-sealos sealctl image-cri-shim lvscare sreg}"
WORK="${WORK:-${HOME}/sealos-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_sealos_build/artifacts"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "SEALOS_REF = ${SEALOS_REF}"
echo "GO_VERSION = ${GO_VERSION}"
echo "BINS       = ${BINS}"
echo "ARTIFACTS  = ${ARTIFACT_DIR}"
echo "=================="

# ---------------------------------------------------------------- 1. 依赖
log "安装基础依赖（含 arm64 交叉工具链）"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git curl ca-certificates build-essential zip unzip xz-utils >/dev/null
CROSS_OK=0
if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
     gcc-aarch64-linux-gnu libc6-dev-arm64-cross >/dev/null 2>&1; then
  CROSS_OK=1
  log "交叉工具链：$(aarch64-linux-gnu-gcc -dumpversion)"
else
  log "WARN: arm64 交叉工具链装不上，跳过 arm64"
fi

# ---------------------------------------------------------------- 2. Go 工具链
need_go=1
if command -v go >/dev/null 2>&1; then
  cur="$(go env GOVERSION 2>/dev/null | sed 's/^go//')"
  log "runner 自带 go ${cur}"
  if [ "$(printf '%s\n%s\n' "1.23" "${cur}" | sort -V | head -1)" = "1.23" ]; then
    need_go=0
  fi
fi
if [ "${need_go}" = "1" ]; then
  log "下载 go${GO_VERSION}"
  mkdir -p "${WORK}"
  curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o "${WORK}/go.tgz"
  rm -rf "${WORK}/go"
  tar -C "${WORK}" -xzf "${WORK}/go.tgz"
  export PATH="${WORK}/go/bin:${PATH}"
fi
export GOTOOLCHAIN=local
log "$(go version)"

# ---------------------------------------------------------------- 3. 源码
log "克隆 ${REPO_URL} (${SEALOS_REF})"
rm -rf "${WORK}/src"
git -c core.autocrlf=false clone --filter=blob:none --depth 1 --single-branch \
  --branch "${SEALOS_REF}" "${REPO_URL}" "${WORK}/src"
cd "${WORK}/src"
COMMIT="$(git rev-parse HEAD)"
# 浅克隆拿不到 tag，允许 describe 失败，退回分支名
VER="$(git describe --tags --abbrev=0 2>/dev/null || echo "${SEALOS_REF}")"
log "commit ${COMMIT} ($(git log -1 --format=%cd --date=short)) version=${VER}"

[ -f lifecycle/Makefile ] || { echo "FATAL: lifecycle/Makefile 不存在，上游布局又变了" >&2; exit 1; }

# ---------------------------------------------------------------- 4. 构建 amd64（必须成功）
cd lifecycle
log "make build PLATFORM=linux_amd64 BINS=\"${BINS}\""
make build PLATFORM=linux_amd64 BINS="${BINS}" VERSION="${VER}" GIT_TAG="${VER}" GIT_COMMIT="${COMMIT:0:7}"

for f in ${BINS}; do
  [ -f "bin/linux_amd64/${f}" ] || { echo "FATAL: 缺少 bin/linux_amd64/${f}" >&2; exit 1; }
done

# ---------------------------------------------------------------- 5. 构建 arm64（尽力而为）
ARM64_OK=0
if [ "${CROSS_OK}" = "1" ]; then
  log "make build.multiarch PLATFORMS=linux_arm64"
  if make build.multiarch PLATFORMS=linux_arm64 BINS="${BINS}" CC_linux_arm64=aarch64-linux-gnu-gcc \
       VERSION="${VER}" GIT_TAG="${VER}" GIT_COMMIT="${COMMIT:0:7}" >"${WORK}/arm64.log" 2>&1; then
    ARM64_OK=1
    log "arm64 构建成功"
  else
    log "WARN: arm64 构建失败（上游要求 CGO 静态交叉链，属已知难点），日志见 arm64.log"
    tail -15 "${WORK}/arm64.log" || true
  fi
fi

# ---------------------------------------------------------------- 6. 验证
log "冒烟测试"
./bin/linux_amd64/sealos version
./bin/linux_amd64/sealctl version || true
file bin/linux_amd64/sealos

# ---------------------------------------------------------------- 7. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/linux_amd64"
for f in ${BINS}; do cp -f "bin/linux_amd64/${f}" "${ARTIFACT_DIR}/linux_amd64/"; done
if [ "${ARM64_OK}" = "1" ]; then
  mkdir -p "${ARTIFACT_DIR}/linux_arm64"
  for f in ${BINS}; do cp -f "bin/linux_arm64/${f}" "${ARTIFACT_DIR}/linux_arm64/"; done
fi
cp -f ../LICENSE.md ../README.md "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f "${WORK}/arm64.log" "${ARTIFACT_DIR}/" 2>/dev/null || true

{
  echo "project=labring/sealos"
  echo "ref=${SEALOS_REF}"
  echo "commit=${COMMIT}"
  echo "version=${VER}"
  echo "go=$(go version)"
  echo "bins=${BINS}"
  echo "linux_amd64=ok"
  echo "linux_arm64=$([ "${ARM64_OK}" = "1" ] && echo ok || echo skipped)"
  echo "--- sealos version ---"
  ./bin/linux_amd64/sealos version 2>&1 || true
} >"${ARTIFACT_DIR}/VERSION.txt"

cd "${ARTIFACT_DIR}"
tar -czf "${REPOSITORY_ROOT}/_sealos_build/sealos-${VER}-linux-amd64.tar.gz" \
  linux_amd64 VERSION.txt LICENSE.md README.md 2>/dev/null || true
zip -qr "${REPOSITORY_ROOT}/_sealos_build/sealos-${VER}-linux-amd64.zip" linux_amd64 VERSION.txt
if [ "${ARM64_OK}" = "1" ]; then
  tar -czf "${REPOSITORY_ROOT}/_sealos_build/sealos-${VER}-linux-arm64.tar.gz" \
    linux_arm64 VERSION.txt LICENSE.md README.md 2>/dev/null || true
fi

log "产物清单："
find "${REPOSITORY_ROOT}/_sealos_build" -type f -printf '%12s  %p\n' | sort -k2
