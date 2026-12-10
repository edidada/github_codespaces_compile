#!/bin/bash
# Sealos（labring/sealos）源码构建：sealos CLI + sealctl + image-cri-shim + lvscare + sreg。
#
# 上游 2026 年重构过布局，根目录已经没有 Makefile：
#   CLI 与运维二进制的构建入口在 lifecycle/（module github.com/labring/sealos），
#   其余 controllers / service / webhooks 是集群侧组件，各自独立 go.work，
#   不在本流水线范围（它们靠镜像交付，不做单机产物）。
# lifecycle/Makefile 的 go.build 先试 CGO_ENABLED=1 再无条件覆盖成 CGO_ENABLED=0 + 静态标签，
# 所以最终产物是纯静态二进制，跨发行版可直接跑。
set -euo pipefail

SEALOS_REF="${SEALOS_REF:-main}"
REPO_URL="${REPO_URL:-https://github.com/labring/sealos.git}"
GO_VERSION="${GO_VERSION:-1.23.12}"
BINS="${BINS:-sealos sealctl image-cri-shim lvscare sreg}"
PLATFORMS="${PLATFORMS:-linux_amd64 linux_arm64}"
WORK="${WORK:-${HOME}/sealos-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_sealos_build/artifacts"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "SEALOS_REF = ${SEALOS_REF}"
echo "GO_VERSION = ${GO_VERSION}"
echo "BINS       = ${BINS}"
echo "PLATFORMS  = ${PLATFORMS}"
echo "ARTIFACTS  = ${ARTIFACT_DIR}"
echo "=================="

# ---------------------------------------------------------------- 1. 依赖
log "安装基础依赖"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git curl ca-certificates build-essential zip unzip xz-utils >/dev/null

# ---------------------------------------------------------------- 2. Go 工具链
need_go=1
if command -v go >/dev/null 2>&1; then
  cur="$(go env GOVERSION 2>/dev/null | sed 's/^go//')"
  log "runner 自带 go ${cur}"
  # go.mod 要求 go 1.23；版本够就用现成的
  if [ "$(printf '%s\n%s\n' "1.23" "${cur}" | sort -V | head -1)" = "1.23" ]; then
    need_go=0
  fi
fi
if [ "${need_go}" = "1" ] || [ ! -d "${WORK}/go" ]; then
  log "下载 go${GO_VERSION}"
  mkdir -p "${WORK}"
  curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o "${WORK}/go.tgz"
  rm -rf "${WORK}/go"
  tar -C "${WORK}" -xzf "${WORK}/go.tgz"
  export PATH="${WORK}/go/bin:${PATH}"
fi
export GOTOOLCHAIN=local
export GOFLAGS="${GOFLAGS:-}"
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

# ---------------------------------------------------------------- 4. 构建
cd lifecycle
log "make build.multiarch PLATFORMS=\"${PLATFORMS}\" BINS=\"${BINS}\""
make build.multiarch PLATFORMS="${PLATFORMS}" BINS="${BINS}" \
  VERSION="${VER}" GIT_TAG="${VER}" GIT_COMMIT="${COMMIT:0:7}"

# ---------------------------------------------------------------- 5. 验证
log "冒烟测试"
for f in ${BINS}; do
  for p in ${PLATFORMS}; do
    [ -f "bin/${p}/${f}" ] || { echo "FATAL: 缺少 bin/${p}/${f}" >&2; exit 1; }
  done
done
./bin/linux_amd64/sealos version
./bin/linux_amd64/sealctl version || true
file bin/linux_amd64/sealos bin/linux_arm64/sealos
# 静态二进制不应有动态依赖
if ldd bin/linux_amd64/sealos >/dev/null 2>&1; then
  echo "WARN: sealos 不是静态链接" >&2
  ldd bin/linux_amd64/sealos || true
else
  log "sealos 为静态链接（ldd 无依赖）"
fi

# ---------------------------------------------------------------- 6. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}"
for p in ${PLATFORMS}; do
  mkdir -p "${ARTIFACT_DIR}/${p}"
  for f in ${BINS}; do cp -f "bin/${p}/${f}" "${ARTIFACT_DIR}/${p}/"; done
done
cp -f ../LICENSE.md ../README.md "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f Makefile "${ARTIFACT_DIR}/lifecycle-Makefile.txt" 2>/dev/null || true

{
  echo "project=labring/sealos"
  echo "ref=${SEALOS_REF}"
  echo "commit=${COMMIT}"
  echo "version=${VER}"
  echo "go=$(go version)"
  echo "platforms=${PLATFORMS}"
  echo "bins=${BINS}"
  echo "--- sealos version ---"
  ./bin/linux_amd64/sealos version 2>&1 || true
} >"${ARTIFACT_DIR}/VERSION.txt"

cd "${ARTIFACT_DIR}"
for p in ${PLATFORMS}; do
  arch="${p#linux_}"
  tar -czf "${REPOSITORY_ROOT}/_sealos_build/sealos-${VER}-linux-${arch}.tar.gz" \
    "${p}" VERSION.txt LICENSE.md README.md 2>/dev/null || true
done
# zip 只给 amd64，跨平台取用方便
zip -qr "${REPOSITORY_ROOT}/_sealos_build/sealos-${VER}-linux-amd64.zip" linux_amd64 VERSION.txt

log "产物清单："
find "${REPOSITORY_ROOT}/_sealos_build" -type f -printf '%12s  %p\n' | sort -k2
